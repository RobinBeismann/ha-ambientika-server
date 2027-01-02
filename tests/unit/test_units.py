"""Units, commands by hand, entities, options, DNS and the cloud."""

import json
import re
from datetime import timedelta

import pytest
from ambientika import cloud, dns, mqtt, units
from ambientika import http as requests
from ambientika.core import App, load_options, utcnow
from ambientika.discovery import unit_entities
from ambientika.protocol import MODES, FrameReader
from ambientika.web import overview
from conftest import UNIT, FakeConnection, connect, flush, receive, say, status_frame

FIRMWARE = "032000112233445501010e01010e02040200"
PING = "0420001122334455"
SPEED_MODES = ("heat_recovery", "extraction", "intake", "master_slave_flow", "slave_master_flow")
CONFIG = "homeassistant/{}/ambientika_001122334455/{}/config"


# ---- connecting ----


def test_first_status_announces_the_unit(app):
    device, _ = connect(app)
    messages = flush(app)
    assert device.online and messages[f"ambientika/{UNIT}/availability"] == "online"
    assert json.loads(messages[f"ambientika/{UNIT}/state"])["operating_mode"] == "heat_recovery"
    assert messages[CONFIG.format("fan", "ventilation")]


def test_firmware_before_the_first_status_is_kept(app):
    connection = receive(app, FIRMWARE)
    assert not app.devices[UNIT].online
    connect(app, connection)
    assert json.loads(flush(app)[f"ambientika/{UNIT}/state"])["radio_firmware"] == "1.1.14"


def test_newest_connection_is_used(app):
    _, old = connect(app)
    _, new = connect(app)
    say(app, "operating_mode", "night")
    assert not old.sent and len(new.sent) == 1


def test_eight_units(app):
    for number in range(1, 9):
        connect(app, serial=f"0011223344{number:02X}")
    assert len(app.devices) == 8


def test_silent_unit_goes_offline_and_comes_back(app):
    device, _ = connect(app)
    device.last_seen = utcnow() - timedelta(seconds=101)
    units.check_health(app)
    assert flush(app)[f"ambientika/{UNIT}/availability"] == "offline"
    connect(app)
    assert flush(app)[f"ambientika/{UNIT}/availability"] == "online"


@pytest.mark.parametrize("fail", ["error", "closed"])
def test_unit_goes_offline_when_sending_fails(app, fail):
    device, connection = connect(app)
    connection.fail = fail
    say(app, "operating_mode", "night")
    assert not device.online


def test_unconfirmed_command_is_reported_once(new_app):
    app = new_app(log_level="warning")
    device, _ = connect(app)
    say(app, "operating_mode", "night")
    device.awaiting_since -= timedelta(seconds=46)
    units.check_health(app)
    units.check_health(app)
    assert sum("did not confirm" in line for line in app.lines) == 1


def test_garbage_only_reaches_the_log(new_app):
    app = new_app(log_level="warning")
    receive(app, b"GET / HTTP/1.1\r\n\r\n")
    assert not app.devices and "Unknown bytes" in app.lines[0]


# ---- commands ----


@pytest.mark.parametrize(("silent", "flag"), [(True, "02"), (False, "01")])
def test_flag_of_new_units(new_app, silent, flag):
    app = new_app(silent_commands=silent)
    _, connection = connect(app)
    say(app, "operating_mode", "night")
    assert connection.sent == ["02200011223344550103000102" + flag]


@pytest.mark.parametrize("length", [19, 21])
def test_older_units_get_13_bytes(app, length):
    _, connection = connect(app, length=length, header=0)
    say(app, "operating_mode", "night")
    assert len(connection.sent[0]) == 26 and connection.sent[0].startswith("0200")


def test_chosen_flag_is_used_and_stored(app, new_app):
    _, connection = connect(app)
    say(app, "command_flag", "not_available")
    say(app, "operating_mode", "night")
    assert connection.sent[0].endswith("00")
    again = new_app()
    again.load_settings()
    assert again.settings[UNIT]["command_flag"] == "not_available"


def test_changes_that_arrive_together_become_one_command(app):
    _, connection = connect(app, mode=11)
    say(app, "power", "ON", force=False)
    say(app, "speed_step", 3, force=False)
    units.send_pending(app)
    assert not connection.sent
    units.send_pending(app, force=True)
    assert connection.sent == ["0220001122334455010202010202"]


@pytest.mark.parametrize(("last", "field", "value", "mode"), [(0, "power", "ON", "00"), (11, "hvac_mode", "fan_only", "02")])
def test_turning_on(app, last, field, value, mode):
    _, connection = connect(app, mode=11, last=last)
    say(app, field, value)
    assert connection.sent[0][18:20] == mode


@pytest.mark.parametrize(("field", "value"), [("power", "OFF"), ("hvac_mode", "off"), ("speed_step", 0), ("operating_mode", "off")])
def test_turning_off(app, field, value):
    _, connection = connect(app)
    say(app, field, value)
    assert connection.sent[0][18:20] == "0b"


@pytest.mark.parametrize(
    ("first", "second", "mode"), [(("operating_mode", "night"), ("power", "OFF"), "0b"), (("power", "OFF"), ("operating_mode", "night"), "03")]
)
def test_last_of_two_contradicting_requests_wins(app, first, second, mode):
    _, connection = connect(app)
    say(app, *first, force=False)
    say(app, *second)
    assert [frame[18:20] for frame in connection.sent] == [mode]


def test_nothing_is_sent_when_nothing_changes(app):
    _, connection = connect(app)
    for field, value in (("operating_mode", "heat_recovery"), ("power", "ON"), ("speed_step", 1)):
        say(app, field, value)
    assert not connection.sent


@pytest.mark.parametrize("mode", [mode for mode in MODES if mode != "off"])
def test_speed_keeps_the_mode_or_changes_to_heat_recovery(app, mode):
    """Same table as in SoftwareSchmied/ha-ambientika-ventilation (MODE_WRITABLE_FIELDS)."""
    _, connection = connect(app, mode=MODES.index(mode))
    say(app, "speed_step", 2)
    sent = bytes.fromhex(connection.sent[0])
    assert (MODES[sent[9]], sent[10]) == (mode if mode in SPEED_MODES else "heat_recovery", 1)


def test_automatic_night_speed_is_never_written_back(app):
    connect(app, speed=1)
    _, connection = connect(app, mode=3, speed=3)
    say(app, "operating_mode", "heat_recovery")
    assert bytes.fromhex(connection.sent[0])[10] == 1


@pytest.mark.parametrize(("percent", "code"), [(40, 0), (50, 0), (55, 1), ("75.0", 2)])
def test_humidity_in_percent(app, percent, code):
    _, connection = connect(app, mode=1, level=0 if code == 1 else 1)
    say(app, "target_humidity", percent)
    assert bytes.fromhex(connection.sent[0])[11] == code


@pytest.mark.parametrize(("field", "value"), [
    ("humidity_level", "dry"), ("light_sensor_level", "off"), ("operating_mode", "turbo"), ("fan_speed", "night"), ("speed_step", 9),
    ("speed_step", "x"), ("speed_step", "inf"), ("target_humidity", "nan"), ("something", 1), ("command_flag", "x"), ("speed_day", "low"),
])  # fmt: skip
def test_refused_command_shows_the_real_state(app, field, value):
    _, connection = connect(app)
    flush(app)
    say(app, field, value)
    assert not connection.sent and f"ambientika/{UNIT}/state" in flush(app)


def test_retained_commands_unknown_units_and_other_topics(app):
    _, connection = connect(app)
    say(app, "operating_mode", "night", retain=True)
    say(app, "power", "ON", serial="AABBCCDDEEFF")
    mqtt.handle(app, f"other/{UNIT}/set/power", "OFF")
    units.send_pending(app, force=True)
    assert not connection.sent


def test_slaves_take_no_commands(app):
    _, connection = connect(app, role=2)
    say(app, "operating_mode", "night")
    say(app, "reset_filter", "PRESS")
    assert not connection.sent


def test_filter_reset(app):
    _, connection = connect(app, filter=2)
    say(app, "reset_filter", "PRESS")
    assert connection.sent == ["022000112233445503"]


def test_beep_test_repeats_the_state(app):
    device, connection = connect(app)
    units.send_test(app, device, "schedule_off")
    assert connection.sent == ["0220001122334455010200010201"]


# ---- outdoor weather ----


def test_weather_is_answered_once_per_minute(app):
    _, connection = connect(app)
    receive(app, PING, connection)
    assert not connection.sent
    app.weather = 17.12, 89, utcnow()
    for _ in range(3):
        receive(app, PING, connection)
    assert connection.sent == ["022000112233445504b0065901"]


def test_outdated_weather_is_never_sent(app):
    _, connection = connect(app)
    app.weather = 1, 89, utcnow() - timedelta(hours=4)
    receive(app, PING, connection)
    assert not connection.sent


# ---- Home Assistant ----


def test_entities_of_the_cloud_integration(app):
    device, _ = connect(app)
    found = {"/".join((topic.split("/")[1], topic.split("/")[3])) for topic in unit_entities(app, device)}
    assert found >= set(
        ["climate/climate", "fan/ventilation", "select/operating_mode", "select/humidity_level", "select/light_sensor_level", "button/reset_filter", "sensor/temperature", "sensor/humidity", "sensor/air_quality", "sensor/filter_status", "sensor/fan_speed", "sensor/dew_point", "sensor/absolute_humidity", "sensor/last_operating_mode", "sensor/device_role", "sensor/radio_firmware", "sensor/micro_firmware", "sensor/radio_at_firmware", "binary_sensor/humidity_alarm", "binary_sensor/filter_problem", "binary_sensor/night", "binary_sensor/schedule", "binary_sensor/power"]
    )


def test_entities_are_unique_and_use_existing_values(app):
    device, _ = connect(app)
    entities = [entity for entity in unit_entities(app, device).values() if entity]
    assert len({entity["unique_id"] for entity in entities}) == len(entities)
    assert set(re.findall(r"value_json\.(\w+)", json.dumps(entities))) <= set(units.state_payload(app, device))


def test_controls_vanish_when_a_master_becomes_a_slave(app):
    connect(app)
    flush(app)
    connect(app, role=1)
    messages = flush(app)
    assert messages[CONFIG.format("fan", "ventilation")] == "" and messages[CONFIG.format("sensor", "temperature")]


def test_twilight_sensor_only_for_units_that_have_one(app):
    connect(app, light=0)
    assert flush(app)[CONFIG.format("select", "light_sensor_level")] == ""
    connect(app, light=1)
    assert flush(app)[CONFIG.format("select", "light_sensor_level")]


def test_english_names(new_app):
    app = new_app(language="en")
    connect(app)
    assert json.loads(flush(app)[CONFIG.format("fan", "ventilation")])["name"] == "Ventilation"


def test_everything_is_published_when_home_assistant_starts(app):
    connect(app)
    flush(app)
    mqtt.handle(app, "homeassistant/status", "online")
    assert len(flush(app)) > 25


def test_nothing_is_queued_without_a_broker(app):
    app.mqtt_online = False
    connect(app)
    assert not app.outbox


# ---- options ----


def test_options_of_home_assistant(tmp_path):
    (tmp_path / "options.json").write_text('{"mqtt_host": "h", "silent_commands": false, "devices": [{"serial": "1", "name": "a"}]}')
    options = load_options(str(tmp_path / "options.json"), {"SUPERVISOR_TOKEN": "t"})
    assert options == {"mqtt_host": "h", "silent_commands": False, "devices": [{"serial": "1", "name": "a"}], "supervisor_token": "t"}


def test_environment_variables():
    options = load_options("/none", {
        "AMBIENTIKA_MQTT_PORT": "1884", "AMBIENTIKA_SILENT_COMMANDS": "false", "AMBIENTIKA_DEVICES": '[{"serial": "1"}]', "OTHER": "x",
    })  # fmt: skip
    assert options == {"mqtt_port": 1884, "silent_commands": False, "devices": [{"serial": "1"}]}


@pytest.mark.parametrize("name", ["settings.json", "zones.json", "cloud.json"])
@pytest.mark.parametrize("text", ["{", "[]", "7", ""])
def test_broken_files_do_not_stop_the_app(tmp_path, name, text):
    (tmp_path / name).write_text(text)
    app = App({"data_path": str(tmp_path), "log_level": "error", "cloud_username": "u"})
    app.load_settings()
    connect(app)
    assert overview(app)["devices"][0]["online"]


def answer_with(monkeypatch, answer):
    """Replace all requests. answer gets method, url and the body; it returns the JSON."""
    calls = []

    async def request(method, url, *, body=None, token="", timeout=20):
        calls.append((method, url, body, token))
        result = answer(url, body)
        if isinstance(result, Exception):
            raise result
        return result

    for module in (requests, mqtt, cloud):
        monkeypatch.setattr(module, "request", request)
    return calls


async def test_broker_from_the_supervisor(new_app, monkeypatch):
    answer_with(monkeypatch, lambda *_: {"data": {"host": "core-mosquitto", "port": 1883, "username": "u", "password": "p", "ssl": False}})
    found = await mqtt.broker_settings(new_app(supervisor_token="t"))
    assert found == {"hostname": "core-mosquitto", "port": 1883, "username": "u", "password": "p"}
    with pytest.raises(requests.RequestError):
        await mqtt.broker_settings(new_app())


# ---- DNS server ----


def test_command_line_of_dnsmasq(new_app):
    arguments = dns.arguments(new_app(dns_redirect_ip="192.168.1.10", dns_upstream="192.168.1.1:5353").config)
    assert {"--address=/app.ambientika.eu/192.168.1.10", "--local=/app.ambientika.eu/", "--server=192.168.1.1#5353", "--port=53"} <= set(arguments)
    assert "--log-queries" not in arguments


def test_dns_server_with_a_missing_option(new_app):
    app = new_app(dns_enabled=True, dns_redirect_ip="192.168.1.10")
    server = dns.DnsServer(app)
    server.check()
    assert "dns_upstream is missing" in app.dns_status and server.process is None


def test_dns_server_is_off_by_default(app):
    dns.DnsServer(app).check()
    assert app.dns_status == "off"


# ---- names and groups ----


def test_all_settings_of_a_unit_are_kept(app, new_app):
    connect(app, role=2)
    for values in ({"command_flag": "none"}, {"master": "aa:bb:cc:dd:ee:ff"}, {"name": " Speisekammer "}):
        units.change_settings(app, UNIT, values)
    again = new_app()
    again.load_settings()
    connect(again, role=2)
    shown = overview(again)["devices"][0]
    assert (shown["name"], shown["follows"], shown["active_flag"]) == ("Speisekammer", "AABBCCDDEEFF", "none")


def test_new_name_is_published(app):
    connect(app)
    flush(app)
    units.change_settings(app, UNIT, {"name": "Bad"})
    assert json.loads(flush(app)[CONFIG.format("fan", "ventilation")])["device"]["name"] == "Bad"


def test_options_name_a_unit_but_the_web_page_wins(new_app):
    app = new_app(devices=[{"serial": "00:11:22:33:44:55", "name": "A", "master": "AA-BB-CC-DD-EE-01"}])
    device, _ = connect(app, role=1)
    assert device.name == "A" and overview(app)["devices"][0]["follows"] == "AABBCCDDEE01"
    units.change_settings(app, UNIT, {"master": ""})
    assert overview(app)["devices"][0]["follows"] == ""


def test_master_follows_nobody(new_app):
    app = new_app(devices=[{"serial": UNIT, "master": "AABBCCDDEE01"}])
    connect(app)
    assert overview(app)["devices"][0]["follows"] == ""


@pytest.mark.parametrize("values", [{"name": "x" * 61}, {"master": "12"}, {"master": UNIT}, {"x": "1"}, {"air_zone": "16"}, {"native_role": "x"}])
def test_wrong_settings_are_refused(app, values):
    with pytest.raises(ValueError, match=r"."):
        units.change_settings(app, UNIT, values)
    assert not app.settings


# ---- cloud ----

# Shape of /House/houses-info; two houses use the same zone numbers.
HOUSES = [
    {"id": 1, "name": "Haus", "rooms": [
        {"id": 1, "name": "Bad", "devices": [{"id": 1, "name": "Bad 2", "serialNumber": "001122334455", "role": "Master", "zoneIndex": 3}]},
        {"id": 2, "name": "Arbeit", "devices": [
            {"id": 2, "name": " Arbeitszimmer ", "serialNumber": "AABBCCDDEE01", "role": "SlaveOppositeMaster", "zoneIndex": 3},
            {"id": 3, "name": "Allein", "serialNumber": "AABBCCDDEE02", "role": "SlaveEqualMaster", "zoneIndex": 5},
        ]},
    ]},
    {"id": 2, "name": "Ferienhaus", "zones": [{"rooms": [{"devices": [{"name": "Fremd", "serialNumber": "AABBCCDDEE03", "role": 1, "zoneIndex": 3}]}]}]},
]  # fmt: skip


def cloud_app(new_app):
    return new_app(cloud_username="u", cloud_password="p")


def test_names_and_masters_of_the_cloud():
    assert cloud.parse_houses(HOUSES) == {
        "001122334455": {"name": "Bad 2", "master": "", "zone": "3"},
        "AABBCCDDEE01": {"name": "Arbeitszimmer", "master": "001122334455", "zone": "3"},
        "AABBCCDDEE02": {"name": "Allein", "master": "", "zone": "5"},
        "AABBCCDDEE03": {"name": "Fremd", "master": "", "zone": "3"},
    }


async def test_cloud_names_are_used_and_remembered(new_app, monkeypatch):
    calls = answer_with(monkeypatch, lambda url, _: {"jwtToken": "token"} if "authenticate" in url else HOUSES)
    app = cloud_app(new_app)
    device, _ = connect(app)
    flush(app)
    await cloud.update(app)
    await cloud.update(app)
    assert device.name == "Bad 2" and [call[3] for call in calls] == ["", "token"]
    assert json.loads(flush(app)[CONFIG.format("fan", "ventilation")])["device"]["name"] == "Bad 2"
    again = cloud_app(new_app)
    again.load_settings()
    assert connect(again)[0].name == "Bad 2"


def test_order_of_names(new_app):
    app = new_app(devices=[{"serial": UNIT, "name": "Option"}])
    assert app.unit_name(UNIT) == "Option"
    app.cloud = {UNIT: {"name": "Cloud", "master": ""}}
    assert app.unit_name(UNIT) == "Cloud"
    units.change_settings(app, UNIT, {"name": "Web"})
    assert app.unit_name(UNIT) == "Web"
    units.change_settings(app, UNIT, {"name": ""})
    assert app.unit_name(UNIT) == "Cloud"


@pytest.mark.parametrize(("status", "minutes"), [(0, 11), (500, 11), (401, 361)])
async def test_cloud_out_of_reach(new_app, monkeypatch, status, minutes):
    answer_with(monkeypatch, lambda *_: requests.RequestError("no", status))
    app = cloud_app(new_app)
    app.cloud = {UNIT: {"name": "Alt", "master": ""}}
    await cloud.update(app)
    wait = (app.cloud_next - utcnow()).total_seconds() / 60
    assert app.unit_name(UNIT) == "Alt" and minutes - 2 < wait < minutes


async def test_no_cloud_without_login(app, monkeypatch):
    calls = answer_with(monkeypatch, lambda *_: {})
    await cloud.update(app)
    assert not calls


def test_reader_and_connection_belong_together(app):
    """One connection, split anywhere, is one unit."""
    connection, reader = FakeConnection(), FrameReader()
    frame = status_frame()
    receive(app, frame[:9], connection, reader)
    assert not app.devices
    receive(app, frame[9:], connection, reader)
    assert app.devices[UNIT].connection is connection
