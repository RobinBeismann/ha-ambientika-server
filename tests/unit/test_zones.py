"""Own zones: configuration, sensors, control of the units, texts."""

import copy
import json
from datetime import UTC, datetime, timedelta

import pytest
from ambientika import http as requests
from ambientika import mqtt, reconnect, sensors, units, zone_config, zones
from ambientika.core import Air, Forecast, Lost, utcnow
from ambientika.protocol import Broadcast, absolute_humidity
from ambientika.texts import REASONS, TEXTS
from ambientika.web import overview
from conftest import BATH, OFFICE, connect, flush, zone_data

DAY = {"sun.sun#elevation": 30, "sensor.bath": "50", "sensor.office": "50", "binary_sensor.bed": "off"}


def even():
    """Middle of a half cycle in which the first unit takes in air."""
    return datetime.fromtimestamp(utcnow().timestamp() // 140 * 140 + 30, UTC)


def unit_status(app, serial, connection=None, *, mode=8, speed=1, humidity=50, role=0):
    return connect(
        app, connection, serial=serial, mode=mode, speed=speed, level=2, temperature=21, humidity=humidity, role=role, light=1, schedule=2, header=0
    )[1]


def broadcast(app, zone, direction="intake", house=33272, age=0):
    now = utcnow()
    app.air[zone] = Air(Broadcast(zone, 3, direction, "low", house), "10.0.0.5", now, now - timedelta(seconds=age))


def own_zone(app):
    units.change_settings(app, BATH, {"air_zone": 13})
    units.change_settings(app, OFFICE, {"air_zone": 14})


# ---- configuration ----


def test_missing_values_are_filled_in():
    data = zone_config.check({"zones": [{"name": "A", "units": [{"serial": "aa:00:00:00:00:01"}]}]})
    zone = data["zones"][0]
    assert data["settings"]["half_cycle"] == 70 and data["settings"]["light_entity"] == "sun.sun#elevation"
    assert zone["program"] == "auto" and len(zone["id"]) == 8
    assert zone["units"][0]["serial"] == BATH and set(zone["units"][0]["speeds"]) == {"day", "twilight", "dark", "quiet"}


def test_configuration_is_saved_and_loaded(zone_app, new_app):
    saved = zone_app().zone_config
    assert new_app().zone_config == saved
    assert saved["zones"][0]["units"][0]["humidity_entities"] == ["sensor.bath"]


def test_lists_with_one_entry_without_brackets():
    data = zone_config.check({"zones": {"name": "A", "units": {"serial": BATH}}})
    assert data["zones"][0]["units"][0]["serial"] == BATH


UNIT = {"serial": BATH}


@pytest.mark.parametrize("data", [
    {"zones": [{"name": "A", "units": [UNIT]}, {"name": "B", "units": [UNIT]}]},
    {"zones": [{"name": "A", "id": "x"}, {"name": "B", "id": "x"}]},
    {"zones": [{"units": []}]},
    {"zones": [{"name": "x" * 61}]},
    {"zones": [{"name": "A", "program": "smart"}]},
    {"zones": [{"name": "A", "half_cycle": 20}]},
    {"zones": [{"name": "A", "quiet_off_delay": -1}]},
    {"zones": [{"name": "A", "quiet_off_delay": 241}]},
    {"zones": [{"name": "A", "quiet_on_delay": "x"}]},
    {"zones": [{"name": "A", "air_limit": float("nan")}]},
    {"zones": [{"name": "A", "units": [UNIT | {"speeds": {"day": "turbo"}}]}]},
    {"zones": [{"name": "A", "units": [UNIT | {"temperature_entity": "a.b') }}{{ x"}]}]},
    {"zones": [{"name": "A", "units": [UNIT | {"humidity_on": 50, "humidity_off": 60}]}]},
    {"settings": {"dark_below": 5}},
    {"settings": {"reconnect_action": "homeassistant.restart"}},
    {"settings": {"weather_entity": "sensor.rain"}},
    {"settings": {"weather_entity": "weather.x') }}"}},
    {"settings": {"language": "fr"}},
])  # fmt: skip
def test_mistakes_are_refused(data):
    with pytest.raises(ValueError, match=r"."):
        zone_config.check(data)


def test_old_zones_stay_when_the_new_ones_are_wrong(zone_app):
    app = zone_app()
    with pytest.raises(ValueError, match="name"):
        zones.set_config(app, {"zones": [{"name": ""}]})
    assert app.zones[0]["name"] == "Bad und Büro"


# ---- values of a room ----


def room(app, index):
    return sensors.room(app, app.zones[0]["units"][index])


def test_home_assistant_first_and_the_highest_of_several_sensors(zone_app):
    app = zone_app(values={"sensor.office": "55.5", "sensor.hall": "61", "sensor.office_t": "20"})
    unit_status(app, OFFICE, humidity=90)
    found = room(app, 1)
    assert (found["humidity"], found["temperature"], found["source"]) == (61, 20, "home_assistant")


@pytest.mark.parametrize("value", ["unavailable", "unknown", None, "nan", "text"])
def test_unit_replaces_a_missing_sensor(zone_app, value):
    app = zone_app(values={"sensor.bath": value})
    unit_status(app, BATH, humidity=72)
    assert (room(app, 0)["humidity"], room(app, 0)["source"]) == (72, "unit")


def test_humidity_sensor_is_no_temperature(zone_app):
    app = zone_app(values={"sensor.office_t": "49", "sensor.office": "49", "units": {"sensor.office_t": "%", "sensor.office": "%"}})
    unit_status(app, OFFICE)
    assert (room(app, 1)["temperature"], room(app, 1)["humidity"]) == (21, 49)


def test_old_values_are_not_used(zone_app):
    app = zone_app(values={"sensor.bath": "50"})
    unit_status(app, BATH, humidity=72)
    app.values.time = utcnow() - timedelta(minutes=6)
    assert room(app, 0)["source"] == "unit"


def test_sensor_of_a_unit_is_ignored_while_it_takes_in_outdoor_air(zone_app):
    app = zone_app()
    own_zone(app)
    broadcast(app, 13, "extraction", age=30)
    unit_status(app, BATH, humidity=70)
    broadcast(app, 13, "intake", age=30)
    unit_status(app, BATH, humidity=95)
    assert app.devices[BATH].room["humidity"] == 70


async def test_all_entities_with_one_request(zone_app, monkeypatch):
    app = zone_app()
    app.config["supervisor_token"] = "t"
    asked = []

    async def template(_app, text, timeout):
        asked.append(text)
        return {"sensor.bath": "71", "sun.sun#elevation": -3.5}

    monkeypatch.setattr(sensors, "template", template)
    await sensors.read_values(app)
    await sensors.read_values(app)
    assert len(asked) == 1 and "state_attr('sun.sun', 'elevation')" in asked[0] and "states('sensor.hall')" in asked[0]
    assert sensors.number(app, "sensor.bath") == 71 and sensors.light(app, app.zones[0]) == "twilight"


@pytest.mark.parametrize(
    ("value", "expected"),
    [(12, "day"), (-1, "twilight"), (-10, "dark"), ("on", "day"), (True, "day"), ("off", "dark"), ("twilight", "twilight"), ("unavailable", None)],
)
def test_time_of_day(zone_app, value, expected):
    app = zone_app(values={"sun.sun#elevation": value})
    assert sensors.light(app, app.zones[0]) == expected


def test_brightness_sensor_of_the_zone(zone_app):
    app = zone_app({"light_entity": "sensor.lux", "twilight_below": 50, "dark_below": 5}, {"sun.sun#elevation": 40, "sensor.lux": "20"})
    assert sensors.light(app, app.zones[0]) == "twilight"


OUTDOOR = {"sensor.north": "18", "sensor.garden": "20", "weather#temperature": 22, "weather#humidity": 60}


@pytest.mark.parametrize(("own", "general", "values", "expected"), [
    ("sensor.north", "sensor.garden", OUTDOOR, (18, "own")), ("", "sensor.garden", OUTDOOR, (20, "general")), ("", "", OUTDOOR, (22, "weather")),
    ("sensor.broken", "sensor.garden", OUTDOOR, (20, "general")), ("", "", {}, (None, "none")),
])  # fmt: skip
def test_order_of_outdoor_sources(zone_app, own, general, values, expected):
    data = zone_data(settings={"outdoor_temperature_entity": general})
    data["zones"][0]["units"][0]["outdoor_temperature_entity"] = own
    app = zone_app(values=values)
    zones.set_config(app, data)
    found = room(app, 0)["outdoor"]
    assert (found["temperature"], found["temperature_source"]) == expected


def test_outdoor_values_from_different_sources(zone_app):
    app = zone_app(values=OUTDOOR)
    found = sensors.outdoor(app, {"outdoor_temperature_entity": "sensor.north", "outdoor_humidity_entity": ""})
    assert (found["temperature"], found["humidity"], found["absolute"]) == (18, 60, absolute_humidity(18, 60))


# ---- control ----


@pytest.fixture
def running(zone_app):
    """App with both units connected: app, connection of the bathroom, of the office, and a good moment."""
    app = zone_app({"quiet_entities": "binary_sensor.bed"}, DAY)
    own_zone(app)
    return app, unit_status(app, BATH, mode=0), unit_status(app, OFFICE, mode=0), even()


def seconds(value):
    return timedelta(seconds=value)


def test_start_in_opposite_directions(running):
    app, bath, office, now = running
    zones.update(app, now)
    assert bath.sent == ["0200aa0000000001010801020102"] and office.sent == ["0200aa0000000002010702020102"]


def test_nothing_is_sent_twice_but_what_was_not_taken_over(running):
    app, bath, office, now = running
    zones.update(app, now)
    zones.update(app, now + seconds(5))
    assert len(bath.sent) == 1
    unit_status(app, BATH, bath, mode=8, speed=1)
    zones.update(app, now + seconds(30))
    assert len(bath.sent) == 1 and len(office.sent) == 2


@pytest.mark.parametrize(("wet", "modes"), [("sensor.bath", ["extraction", "intake"]), ("sensor.office", ["intake", "extraction"])])
def test_air_flows_to_the_humid_room(running, wet, modes):
    app, _, _, now = running
    app.values.data[wet] = "80"
    for later in (0, 70):
        zones.update(app, now + seconds(later))
        assert [app.devices[serial].target.mode for serial in (BATH, OFFICE)] == modes


@pytest.mark.parametrize(("own", "expected"), [(0, 140), (200, 200)])
def test_interval_of_the_zone_or_the_general_one(running, own, expected):
    app = running[0]
    zones.set_config(app, zone_data({"half_cycle": own}, {"half_cycle": 140}))
    begin = datetime.fromtimestamp(2 * expected * 10000, UTC)
    modes = []
    for second in (1, expected - 1, expected + 1):
        zones.update(app, begin + seconds(second))
        modes.append(app.devices[BATH].target.mode)
    assert modes == ["intake", "intake", "extraction"]


@pytest.mark.parametrize(("lights", "active"), [
    (("off", "off", "off"), False), (("off", "on", "off"), True), (("on", "on", "on"), True),
    (("unavailable", "off", "on"), True), (("unavailable", None, "off"), False),
])  # fmt: skip
def test_one_of_several_lights_is_enough_for_presence(running, lights, active):
    app, _, _, now = running
    names = ["light.a", "light.b", "light.c"]
    zones.set_config(app, zone_data({"quiet_entities": names}))
    app.values.data.update(zip(names, lights, strict=True))
    zones.update(app, now)
    assert app.runs["z1"].period == ("quiet" if active else "day")
    assert zones.zone_payload(app, app.zones[0])["quiet"] == ("ON" if active else "OFF")


def test_delays_of_the_presence_mode(running):
    app, _, _, now = running
    zones.set_config(app, zone_data({"quiet_entities": ["light.a", "light.b"], "quiet_on_delay": 2, "quiet_off_delay": 10}))
    steps = [
        (0, "off", "off"), (1, "on", "off"), (2, "off", "off"), (3, "on", "off"), (4.9, "on", "on"), (5, "off", "on"),
        (20, "off", "off"), (29, "off", "off"), (29.5, "on", "off"), (29.7, "off", "off"), (39, "off", "off"), (39.8, "off", "off"),
    ]  # fmt: skip
    shown = []
    for minute, a, b in steps:
        app.values.data |= {"light.a": a, "light.b": b}
        zones.update(app, now + timedelta(minutes=minute))
        shown.append(app.runs["z1"].quiet)
    assert shown == [False] * 5 + [True] * 6 + [False]
    # Without entities the mode ends at once.
    app.values.data["light.a"] = "on"
    zones.update(app, now + timedelta(minutes=50))
    zones.update(app, now + timedelta(minutes=53))
    assert app.runs["z1"].quiet
    zones.set_config(app, zone_data({"quiet_off_delay": 10}))
    zones.update(app, now + timedelta(minutes=53.1))
    assert not app.runs["z1"].quiet


def test_first_presence_after_a_start_counts_at_once(running):
    app, _, _, now = running
    zones.set_config(app, zone_data({"quiet_entities": "light.a", "quiet_on_delay": 30}))
    # Nothing was read from Home Assistant yet.
    values, app.values = app.values, None
    zones.update(app, now)
    assert not app.runs["z1"].quiet
    app.values = values
    app.values.data["light.a"] = "on"
    zones.update(app, now + seconds(5))
    assert app.runs["z1"].quiet


def test_speed_for_presence(running):
    app, _, _, now = running
    app.values.data["binary_sensor.bed"] = "on"
    zones.update(app, now)
    assert app.devices[BATH].target.mode == "off" and app.devices[OFFICE].target.speed == "low"


@pytest.mark.parametrize("change", [lambda app: zones.set_config(app, {}), lambda app: zones.set_program(app, "z1", "manual")])
def test_unit_reverses_on_its_own_when_nobody_controls_it(running, change):
    app, bath, _, _ = running
    unit_status(app, BATH, bath, mode=7, speed=1)
    change(app)
    assert bath.sent == ["0200aa0000000001010201020102"]


def test_smart_and_auto_are_never_used(running):
    app, bath, office, now = running
    for step in range(21):
        zones.update(app, now + seconds(35 * step))
    assert {frame[18:20] for frame in bath.sent + office.sent} <= {"07", "08", "0b"}


def test_program_manual(running):
    app, bath, _, now = running
    with pytest.raises(units.UnitError, match="zone"):
        units.add_command(app, app.devices[BATH], {"fan_speed": "low"})
    zones.set_program(app, "z1", "manual")
    zones.update(app, now)
    assert not bath.sent
    units.add_command(app, app.devices[BATH], {"fan_speed": "low"})


def test_darkness_must_last_a_minute(running):
    app, _, _, now = running
    zones.update(app, now)
    app.values.data["sun.sun#elevation"] = -20
    shown = []
    for second in (1, 62):
        zones.update(app, now + seconds(second))
        shown.append(app.runs["z1"].light)
    assert shown == ["day", "dark"]


@pytest.mark.parametrize("confirmed", [True, False])
def test_units_get_their_own_rhythm_when_the_app_ends(running, confirmed):
    app, bath, _, now = running
    if confirmed:
        unit_status(app, BATH, bath, mode=8)
    else:
        zones.update(app, now)
    zones.hand_over(app)
    assert bath.sent[-1][18:20] == "02"


def test_program_and_speeds_from_home_assistant(running):
    app = running[0]
    mqtt.handle(app, "ambientika/zone_z1/set/program", "pendulum")
    mqtt.handle(app, f"ambientika/{BATH}/set/speed_day", "low")
    for topic, payload in (("zone_z1/set/program", "smart"), (f"{BATH}/set/speed_day", "x"), (f"{BATH}/set/speed_x", "low")):
        mqtt.handle(app, f"ambientika/{topic}", payload)
    assert app.zones[0]["program"] == "pendulum" and app.zones[0]["units"][0]["speeds"]["day"] == "low"


def test_units_that_have_not_come_back_are_offline(zone_app):
    app = zone_app()
    unit_status(app, BATH)
    flush(app)
    mqtt.publish_all(app)
    messages = flush(app)
    assert messages[f"ambientika/{OFFICE}/availability"] == "offline" and messages[f"ambientika/{BATH}/availability"] == "online"


def test_entities_of_a_zone(running):
    app = running[0]
    program, climate = "homeassistant/select/ambientika_zone_z1/program/config", f"homeassistant/climate/ambientika_{BATH}/climate/config"
    flush(app)
    mqtt.publish_all(app)
    messages = flush(app)
    assert "auto" in json.loads(messages[program])["options"] and messages[climate] == ""
    assert messages[f"homeassistant/select/ambientika_{BATH}/speed_quiet/config"]
    zones.set_config(app, {})
    messages = flush(app)
    assert messages[program] == "" and messages[climate]


def test_zone_state_is_published_only_when_it_changes(running):
    app, _, _, now = running
    zones.update(app, now)
    flush(app)
    zones.update(app, now + seconds(1))
    assert "ambientika/zone_z1/state" not in flush(app)


# ---- native zones ----


@pytest.fixture
def slave(zone_app):
    app = zone_app()
    return app, unit_status(app, BATH, role=2)


def test_house_number_is_never_made_up(slave):
    app, bath = slave
    zones.update(app)
    assert not bath.sent and app.zone_settings["house_id"] == 0


def test_leaving_a_native_zone(slave):
    app, bath = slave
    broadcast(app, 15)
    zones.update(app)
    assert bath.sent == ["0200aa000000000100000ef8810000"]
    assert app.unit_setting(BATH, "native_role") == "slave_opposite_master"
    zones.update(app)
    assert len(bath.sent) == 1, "every setup makes the unit beep"
    unit_status(app, BATH, bath, mode=0)
    zones.update(app)
    assert bath.sent[-1][16:18] == "01"


def test_setup_soon_after_the_first_broadcast(slave):
    app, _ = slave
    zones.update(app)
    assert app.devices[BATH].setup_next - utcnow() < seconds(11)


def test_going_back_to_a_native_zone(slave):
    app, bath = slave
    broadcast(app, 1)
    with pytest.raises(units.UnitError, match="zone"):
        zones.restore_native(app, app.devices[BATH], "slave_opposite_master", "3")
    zones.set_config(app, {})
    with pytest.raises(units.UnitError, match="0 to 15"):
        zones.restore_native(app, app.devices[BATH], "slave_opposite_master", "16")
    zones.restore_native(app, app.devices[BATH], "slave_opposite_master", "3")
    assert bath.sent[-1] == "0200aa0000000001000203f8810000"


# ---- units that do not come back ----


@pytest.fixture
def missing(zone_app, monkeypatch):
    """The office is missing for 10 minutes. calls contains the requests to Home Assistant."""
    app = zone_app()
    app.config["supervisor_token"] = "t"
    app.started = utcnow() - timedelta(minutes=10)
    unit_status(app, BATH)
    calls, domains = [], ["light", "unifi"]

    async def home_assistant(_app, path, body=None, timeout=20):
        calls.append(f"{path} {json.dumps(body)}")
        return [{"domain": domain} for domain in domains] if path == "services" else {"id": "dev1"}

    monkeypatch.setattr(reconnect, "home_assistant", home_assistant)
    monkeypatch.setattr(requests, "home_assistant", home_assistant)
    return app, calls, domains


async def test_only_the_missing_unit_is_thrown_out(missing):
    app, calls, _ = missing
    await reconnect.reconnect_next(app)
    assert len(calls) == 3 and "aa:00:00:00:00:02" in calls[1]
    assert calls[2] == 'services/unifi/reconnect_client {"device_id": "dev1"}'


async def test_time_to_come_back_after_a_start(missing):
    app, calls, _ = missing
    app.started = utcnow() - timedelta(minutes=4)
    await reconnect.reconnect_next(app)
    assert not calls


async def test_growing_pauses(missing):
    app, _, _ = missing
    now, tries = utcnow(), []
    for minute in (0, 4, 6, 15, 17, 30, 37):
        await reconnect.reconnect_next(app, now + timedelta(minutes=minute))
        tries.append(app.lost[OFFICE].tries)
    assert tries == [1, 1, 2, 2, 3, 3, 4]
    unit_status(app, OFFICE)
    assert not reconnect.missing_units(app) and OFFICE not in app.lost


async def test_pauses_stay_finite(missing):
    app, _, _ = missing
    app.lost[OFFICE] = Lost(tries=5000)
    now = utcnow()
    await reconnect.reconnect_next(app, now)
    assert app.lost[OFFICE].next == now + timedelta(minutes=60)


async def test_one_unit_at_a_time(missing):
    app, _, _ = missing
    app.devices[BATH].online, app.devices[BATH].last_seen = False, utcnow() - timedelta(minutes=8)
    await reconnect.reconnect_next(app)
    assert sum(entry.tries for entry in app.lost.values()) == 1
    await reconnect.reconnect_next(app)
    assert [app.lost[serial].tries for serial in (BATH, OFFICE)] == [1, 1]


async def test_no_reconnect_without_dns_server_or_when_switched_off(missing):
    app, calls, _ = missing
    app.config["dns_enabled"], app.dns_status = True, "not running, see log"
    await reconnect.reconnect_next(app)
    app.config["dns_enabled"] = False
    app.zone_settings["reconnect_action"] = "off"
    await reconnect.reconnect_next(app)
    assert not calls


async def test_omada(missing):
    app, calls, domains = missing
    domains[1] = "tplink_omada"
    await reconnect.reconnect_next(app)
    assert calls[-1] == 'services/tplink_omada/reconnect_client {"mac": "AA-00-00-00-00-02"}'


async def test_own_script(missing):
    app, calls, _ = missing
    app.zone_settings["reconnect_action"] = "script.kick"
    await reconnect.reconnect_now(app, OFFICE)
    assert calls[0].startswith("services/script/kick ") and OFFICE in calls[0]


async def test_explanation_when_nothing_can_disconnect_the_unit(missing):
    app, _, domains = missing
    domains.remove("unifi")
    await reconnect.reconnect_next(app)
    assert "neither UniFi" in app.lost[OFFICE].result
    with pytest.raises(requests.RequestError, match="neither UniFi"):
        await reconnect.reconnect_now(app, OFFICE)


def test_unit_with_wifi_or_dead(missing):
    app, _, _ = missing
    units.change_settings(app, OFFICE, {"air_zone": 14})
    assert not reconnect.missing_units(app)[0].alive
    broadcast(app, 14)
    assert reconnect.missing_units(app)[0].alive


# ---- language and status text ----


@pytest.fixture
def night(zone_app):
    app = zone_app({"quiet_entities": "binary_sensor.bed"}, DAY | {"sun.sun#elevation": -20, "sensor.bath": "30", "sensor.office": "40"})
    own_zone(app)
    unit_status(app, BATH)
    unit_status(app, OFFICE)
    units.change_settings(app, BATH, {"name": "Bad"})
    zones.update(app)
    return app


def test_text_in_both_languages(night):
    assert night.status_text(night.zones[0]) == "Lüftet schwach, weil die Luft trocken ist · jetzt: Nacht"
    night.zone_settings["language"] = "en"
    assert night.status_text(night.zones[0]) == "Low speed, because the air is dry · now: Night"


def test_text_names_the_room_that_blows_out(night):
    night.values.data["sensor.bath"] = "90"
    zones.update(night)
    assert night.status_text(night.zones[0]) == "Entfeuchtet, Abluft: Bad · jetzt: Nacht"


def test_text_when_only_this_unit_is_off(night):
    night.values.data["binary_sensor.bed"] = "on"
    zones.update(night)
    texts = [units.state_payload(night, night.devices[serial])["status_text"] for serial in (BATH, OFFICE)]
    assert texts[0] == "Aus, wie für diese Zeit gewünscht · jetzt: Anwesenheit" and texts[1].startswith("Lüftet schwach")


def test_new_text_is_published_at_once(night):
    flush(night)
    night.values.data["sensor.bath"] = "50"
    zones.update(night)
    messages = flush(night)
    for name in (BATH, OFFICE, "zone_z1"):
        assert json.loads(messages[f"ambientika/{name}/state"])["status_text"].startswith("Pendelt")


def test_every_reason_has_a_text():
    for texts in TEXTS.values():
        assert set(REASONS) <= set(texts)
    assert set(TEXTS["de"]) == set(TEXTS["en"])


def test_new_language_renames_the_entities(night):
    flush(night)
    data = copy.deepcopy(night.zone_config)
    data["settings"]["language"] = "en"
    zones.set_config(night, data)
    messages = flush(night)
    assert json.loads(messages[f"homeassistant/sensor/ambientika_{BATH}/airflow/config"])["name"] == "Airflow"
    assert json.loads(messages["homeassistant/select/ambientika_zone_z1/program/config"])["name"] == "Program"
    assert overview(night)["language"] == "en"


# ---- forecast ----


def test_forecast_looks_at_24_hours_and_gets_old(zone_app):
    app = zone_app(settings={"forecast": True})
    now = utcnow()
    hours = [{"time": now + timedelta(hours=hour), "temperature": float(hour), "absolute": 10.0} for hour in range(48)]
    app.forecast = Forecast("weather.home", hours, now)
    found = sensors.outlook(app, now)
    assert found.temperature == 24 and len(found.absolute) == 25
    assert sensors.outlook(app, now + timedelta(hours=7)) is None
    app.forecast.hours = hours[:6]
    assert sensors.outlook(app, now) is None
    app.forecast.hours = hours
    zones.set_config(app, zone_data())
    assert sensors.outlook(app, now) is None


def test_forecast_of_home_assistant():
    hour = {"datetime": "2027-01-02T00:00:00+00:00", "temperature": 2.7, "humidity": 96}
    answer = {"service_response": {"weather.home": {"forecast": [hour, hour | {"humidity": None}, {"datetime": "x"}]}}}
    assert sensors.forecast_hours(answer, "weather.home") == [
        {"time": datetime(2027, 1, 2, tzinfo=UTC), "temperature": 2.7, "absolute": absolute_humidity(2.7, 96)}
    ]
    for broken in ("text", {}, {"service_response": {"weather.home": {"forecast": [7]}}}):
        with pytest.raises(requests.RequestError):
            sensors.forecast_hours(broken, "weather.home")


async def test_broken_forecast_is_reported_and_the_old_one_stays(zone_app, monkeypatch):
    app = zone_app(settings={"forecast": True, "weather_entity": "weather.home"})
    app.config["supervisor_token"] = "t"
    app.forecast = Forecast("weather.home", [{"time": utcnow()}], utcnow())

    async def home_assistant(*_args):
        raise requests.RequestError("HTTP 500 (Internal Server Error)")

    monkeypatch.setattr(sensors, "home_assistant", home_assistant)
    await sensors.read_forecast(app)
    assert app.forecast.error == "weather.home: HTTP 500 (Internal Server Error)" and len(app.forecast.hours) == 1


def test_overview_is_json(running):
    app, _, _, now = running
    zones.update(app, now)
    shown = json.loads(json.dumps(overview(app)))
    assert isinstance(shown["control"]["zones"][0]["rooms"], list) and len(shown["devices"]) == 2


