"""What the air of a zone does: pure decisions, without units."""

from datetime import UTC, datetime, timedelta

import pytest
from ambientika import zone_config
from ambientika.decision import Decision, Memory, Outlook, decide, unit_target
from ambientika.protocol import absolute_humidity
from conftest import BATH, OFFICE, THIRD, zone_data

START = datetime(2026, 7, 1, 12, tzinfo=UTC)


def room(serial, humidity=50, temperature=21, air=None, outdoor=None):
    absolute = None if humidity is None or temperature is None else absolute_humidity(temperature, humidity)
    return {
        "serial": serial, "humidity": humidity, "temperature": temperature, "absolute": absolute, "air": air,
        "humidity_on": 65, "humidity_off": 58, "outdoor": outdoor,
    }  # fmt: skip


def outside(temperature=None, humidity=None):
    return {"temperature": temperature, "humidity": humidity, "absolute": None if humidity is None else absolute_humidity(temperature, humidity)}


def run(rooms, outdoor=None, memory=None, minute=0, zone=None, outlook=None):
    data = zone_config.check(zone_data(zone))
    rooms = [entry | {"outdoor": entry["outdoor"] or outdoor or outside()} for entry in rooms]
    return decide(data["zones"][0], data["settings"], rooms, memory or Memory(), START + timedelta(minutes=minute), outlook)


def pair(bath=50, office=50, temperature=21):
    return [room(BATH, bath, temperature), room(OFFICE, office, temperature)]


def series(steps, rooms, outdoor=None, **options):
    """Several decisions with one memory. steps: minute and the values for rooms()."""
    memory = Memory()
    return [run(rooms(*values), outdoor, memory, minute, **options) for minute, *values in steps]


def test_normally_the_units_reverse():
    assert run(pair()) == Decision("pendulum", "pendulum")


@pytest.mark.parametrize(("humidities", "extract"), [((70, 50), BATH), ((50, 70), OFFICE)])
def test_air_leaves_through_the_humid_room(humidities, extract):
    decision = run(pair(*humidities))
    assert (decision.pattern, decision.reason, decision.extract) == ("flow", "humidity", [extract])


def test_drying_ends_below_the_lower_limit():
    shown = series([(0, 66), (20, 60), (40, 57), (60, 60)], lambda bath: pair(bath))
    assert [decision.pattern for decision in shown] == ["flow", "flow", "pendulum", "pendulum"]


def test_both_rooms_humid():
    shown = series([(0, 80, 70), (20, 74, 72), (40, 72, 74), (60, 66, 74)], pair)
    assert [decision.extract for decision in shown] == [[BATH], [BATH], [BATH], [OFFICE]]


def test_direction_changes_at_once_when_the_first_room_is_dry():
    shown = series([(0, 80, 50), (5, 55, 80)], pair)
    assert [decision.extract for decision in shown] == [[BATH], [OFFICE]]


def test_direction_lasts_10_minutes():
    shown = series([(0, 80, 75), (5, 70, 80), (11, 70, 80)], pair)
    assert [decision.extract for decision in shown] == [[BATH], [BATH], [OFFICE]]


def test_pause_after_two_hours():
    shown = series([(0, 80), (119, 80), (120, 80), (149, 80), (151, 80)], lambda bath: pair(bath))
    assert [decision.reason for decision in shown] == ["humidity", "humidity", "humidity_pause", "humidity_pause", "humidity"]


def test_outdoor_air_with_more_water_does_not_dry():
    decision = run(pair(70), outside(25, 80))
    assert (decision.reason, decision.speed) == ("humid_outside", "low")


def test_cold_humid_winter_air_dries():
    assert run(pair(70, temperature=20), outside(2, 97)).reason == "humidity"


def test_air_is_judged_where_it_comes_in():
    dry, wet = outside(10, 50), outside(24, 95)
    assert run([room(BATH, 70, outdoor=wet), room(OFFICE, 50, outdoor=dry)]).reason == "humidity"
    assert run([room(BATH, 70, outdoor=dry), room(OFFICE, 50, outdoor=wet)]).reason == "humid_outside"


def test_hot_days():
    assert run(pair(temperature=25), outside(31, 30)).pattern == "off"
    assert run(pair(70, temperature=25), outside(31, 20)).reason == "humidity_hot"
    assert run([room(BATH, 50, 25, 1500), room(OFFICE, 50, 25)], outside(31, 30)).reason == "air_quality"
    assert run(pair(temperature=19), outside(24, 30)).reason == "pendulum"


def test_cooling():
    rooms = [room(BATH, 50, 24), room(OFFICE, 50, 27)]
    decision = run(rooms, outside(17, 60))
    assert (decision.pattern, decision.reason, decision.extract) == ("flow", "cooling", [BATH])
    assert run(rooms, outside(17, 60), zone={"cooling": False}).pattern == "pendulum"
    assert run(rooms, outside(9, 80)).reason == "pendulum", "never in winter, even in a heated room"


def test_no_flutter_when_the_outdoor_air_is_nearly_as_humid():
    inside = absolute_humidity(21, 70)
    memory, shown = Memory(), []
    for minute, gain in ((0, 0.9), (20, 0.5), (40, 0.1), (60, 0.5), (80, 0.9)):
        shown.append(run(pair(70), outside(15, 50) | {"absolute": inside - gain}, memory, minute).reason)
    assert shown == ["humidity", "humidity", "humid_outside", "humid_outside", "humidity"]


def test_bad_air():
    shown = series([(0, 1100), (10, 900), (20, 790)], lambda air: [room(BATH, air=air), room(OFFICE)])
    assert [(decision.reason, decision.speed) for decision in shown] == [("air_quality", "boost")] * 2 + [("pendulum", "wish")]


def test_cold_rooms_get_no_cold_air():
    assert run([room(BATH, 75, 20), room(OFFICE, 50, 15)], outside(-5, 80)).reason == "cold"


def test_dry_air():
    shown = series([(0, 30), (10, 37), (20, 38)], lambda office: pair(40, office))
    assert [decision.reason for decision in shown] == ["dry", "dry", "pendulum"] and shown[0].speed == "low"


def test_without_any_values():
    assert run([room(BATH, None, None), room(OFFICE, None, None)]).pattern == "pendulum"


def test_one_or_three_units():
    assert run([room(BATH, 70)]).extract == [BATH]
    assert run([room(BATH, 70), room(OFFICE), room(THIRD)]).extract == [BATH]


@pytest.mark.parametrize("program", ["off", "manual", "pendulum"])
def test_programs(program):
    assert run(pair(90), zone={"program": program}) == Decision(program, program)


# ---- ventilating ahead ----


def ahead(hours=10, temperature=24, humidity=85):
    """The next 24 hours: some hours with this temperature and humidity, the others cool and dry."""
    return Outlook(temperature, [absolute_humidity(temperature, humidity)] * hours + [absolute_humidity(15, 60)] * (24 - hours))


def test_drying_before_humid_weather():
    assert run(pair(61, temperature=22), outside(15, 60), outlook=ahead()) == Decision("flow", "predrying", [BATH], "wish")


@pytest.mark.parametrize(("humidity", "out", "outlook"), [
    (61, 60, None), (61, 60, ahead(3)), (61, 60, ahead(0)), (56, 60, ahead()), (61, 90, ahead()), (None, 60, ahead()),
], ids=["no forecast", "short", "stays dry", "room dry enough", "outdoor air hardly drier", "no humidity"])  # fmt: skip
def test_no_early_drying(humidity, out, outlook):
    assert run(pair(humidity, temperature=22), outside(15, out), outlook=outlook).reason == "pendulum"


def test_early_drying_ends_below_the_lower_limit():
    shown = series([(0, 61), (20, 55), (40, 52.5), (60, 51), (80, 55)], lambda bath: pair(bath, 45, 22), outside(15, 60), outlook=ahead())
    assert [decision.reason for decision in shown] == ["predrying"] * 3 + ["pendulum"] * 2


def test_forecast_never_holds_back_what_a_room_needs():
    now = outside(15, 60)
    assert run(pair(70, 61, 22), now, outlook=ahead()).reason == "humidity"
    assert run(pair(70, 50, 22), now, outlook=ahead(0)).reason == "humidity"
    assert run([room(BATH, 61, 22, 1500), room(OFFICE, 50, 22)], now, outlook=ahead()).reason == "air_quality"


def test_winter_and_cold_rooms():
    assert run(pair(62), outside(2, 97), outlook=ahead(24, 4, 98)).reason == "pendulum"
    assert run([room(BATH, 61, 22), room(OFFICE, 50, 15)], outside(12, 60), outlook=ahead()).reason == "cold"


HOT = ahead(8, 31, 40)


def test_cooling_in_the_night_before_a_hot_day():
    rooms = [room(BATH, 50, 22), room(OFFICE, 50, 23)]
    decision = run(rooms, outside(16, 60), outlook=HOT)
    assert (decision.reason, decision.extract) == ("precooling", [BATH])


@pytest.mark.parametrize(("humidity", "out", "zone", "outlook"), [
    (50, outside(16, 60), {}, None), (50, outside(16, 60), {}, ahead(8, 22, 40)), (50, outside(9, 60), {}, HOT),
    (50, outside(16, 60), {"cooling": False}, HOT), (37, outside(19, 95), {}, ahead(8, 31, 30)),
], ids=["no forecast", "not hot", "cold night", "cooling off", "muggy night"])  # fmt: skip
def test_no_early_cooling(humidity, out, zone, outlook):
    assert run(pair(humidity, humidity, 22), out, zone=zone, outlook=outlook).reason != "precooling"


def test_early_cooling_ends_2_degrees_below_the_summer_temperature():
    steps = [(0, 22), (60, 21.2), (120, 20.9), (180, 21.5)]
    shown = series(steps, lambda temperature: pair(temperature=temperature), outside(15, 60), outlook=HOT)
    assert [decision.reason for decision in shown] == ["precooling", "precooling", "pendulum", "pendulum"]


def test_summer_rules_come_first():
    assert run(pair(temperature=25), outside(31, 40), outlook=HOT).reason == "heat_protection"


# ---- rhythm and speed ----


def target(index, period="day", second=0, decision=None):
    zone = zone_config.check(zone_data())["zones"][0]
    now = datetime.fromtimestamp(1400 * 10**6 + second, UTC)
    return unit_target(decision or Decision("pendulum", "pendulum"), zone, zone["units"][index], index, period, 70, now)


def test_opposite_directions_that_change_every_70_seconds():
    for second in (0, 69, 70, 139, 140):
        assert target(0, second=second)[0] != target(1, second=second)[0]
    assert [target(0, second=second)[0] for second in (0, 69, 70, 140)] == ["intake", "intake", "extraction", "intake"]


@pytest.mark.parametrize(("index", "period", "speed"), [(0, "day", "medium"), (1, "day", "high"), (1, "twilight", "medium"), (1, "quiet", "low")])
def test_wanted_speed(index, period, speed):
    assert target(index, period)[1] == speed


def test_wanted_speed_off():
    assert target(0, "quiet")[0] == "off"


def test_louder_than_wanted_only_by_day():
    drying = Decision("flow", "humidity", [BATH], "boost")
    assert [target(0, "day", decision=drying)[1], target(0, "dark", decision=drying)[1], target(1, "day", decision=drying)[1]] == ["high", "low", "high"]
