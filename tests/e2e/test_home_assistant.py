"""The complete chain: simulated unit <-> app <-> MQTT <-> real Home Assistant."""

import re
import time

import pytest
from conftest import wait_for
from fan_simulator import FanSimulator

FAN = "fan.schlafzimmer_luftung"
CLIMATE = "climate.schlafzimmer"
MODE = "select.schlafzimmer_betriebsart"

pytestmark = pytest.mark.usefixtures("ha")


@pytest.fixture
def unit(ha, fan):
    wait_for(lambda: ha.state(MODE)["state"] == "heat_recovery", 20, "unit in Home Assistant")
    fan.commands.clear()
    return fan


def one_command(unit):
    """Exactly one frame may arrive: each additional one could beep again."""
    wait_for(lambda: unit.commands, 5, "command at the unit")
    time.sleep(1)
    assert len(unit.commands) == 1, [c.hex() for c in unit.commands]
    return unit.commands[0]


def test_unit_appears_with_all_values(ha, unit):
    states = ha.states()
    expected = {
        CLIMATE: "fan_only", FAN: "on", MODE: "heat_recovery",
        "select.schlafzimmer_feuchteziel": "normal", "select.schlafzimmer_dammerungssensor": "low",
        "select.schlafzimmer_befehlskennung": "auto",
        "sensor.schlafzimmer_temperatur": "22", "sensor.schlafzimmer_luftfeuchtigkeit": "48",
        "sensor.schlafzimmer_taupunkt": "10.5", "sensor.schlafzimmer_absolute_feuchte": "9.3",
        "sensor.schlafzimmer_luftqualitat": "very_good", "sensor.schlafzimmer_filterstatus": "good",
        "sensor.schlafzimmer_lufterstufe": "low", "sensor.schlafzimmer_signalstarke": "-48",
        "sensor.schlafzimmer_gerаterolle".replace("а", "a"): "master",
        "binary_sensor.schlafzimmer_eingeschaltet": "on", "binary_sensor.schlafzimmer_feuchtealarm": "off",
        "binary_sensor.schlafzimmer_filter_prufen": "off", "binary_sensor.schlafzimmer_nacht_erkannt": "off",
        "binary_sensor.schlafzimmer_zeitplan": "off", "binary_sensor.schlafzimmer_lokale_verbindung": "on",
    }
    found = {e: states[e]["state"] if e in states else "missing" for e in expected}
    assert found == expected
    assert "button.schlafzimmer_filterstatus_zurucksetzen" in states
    climate = states[CLIMATE]["attributes"]
    assert (climate["current_temperature"], climate["current_humidity"], climate["humidity"]) == (22, 48, 60)
    assert climate["preset_mode"] == "heat_recovery" and climate["fan_mode"] == "low"
    assert states[FAN]["attributes"]["percentage"] == 33


def test_select_mode(ha, unit):
    ha.call("select.select_option", MODE, option="night")
    assert one_command(unit).hex() == "0220001122334455010300010202"
    wait_for(lambda: ha.state(MODE)["state"] == "night")
    assert ha.state(FAN)["attributes"]["preset_mode"] == "night"
    assert ha.state(CLIMATE)["attributes"]["preset_mode"] == "night"


def test_fan_speed_off_and_on(ha, unit):
    ha.call("fan.set_percentage", FAN, percentage=100)
    assert one_command(unit)[9:11] == bytes([2, 2])
    wait_for(lambda: ha.state(FAN)["attributes"]["percentage"] == 100)
    unit.commands.clear()
    ha.call("fan.turn_off", FAN)
    assert one_command(unit)[9] == 11
    wait_for(lambda: ha.state(FAN)["state"] == "off" and ha.state(CLIMATE)["state"] == "off")
    unit.commands.clear()
    ha.call("fan.turn_on", FAN, percentage=66)
    assert one_command(unit)[9:11] == bytes([2, 1]), "power and speed must be one command"
    wait_for(lambda: ha.state(FAN)["state"] == "on")


def test_climate_controls(ha, unit):
    ha.call("climate.set_preset_mode", CLIMATE, preset_mode="auto")
    assert one_command(unit)[9] == 1
    wait_for(lambda: ha.state(CLIMATE)["attributes"]["preset_mode"] == "auto")
    unit.commands.clear()
    ha.call("climate.set_humidity", CLIMATE, humidity=40)
    assert one_command(unit)[9:12] == bytes([1, 0, 0])
    wait_for(lambda: ha.state(CLIMATE)["attributes"]["humidity"] == 40)
    unit.commands.clear()
    ha.call("climate.set_fan_mode", CLIMATE, fan_mode="medium")
    assert one_command(unit)[9:11] == bytes([2, 1])
    unit.commands.clear()
    wait_for(lambda: ha.state(CLIMATE)["attributes"]["fan_mode"] == "medium")
    ha.call("climate.set_hvac_mode", CLIMATE, hvac_mode="off")
    assert one_command(unit)[9] == 11


def test_flag_can_be_chosen_in_home_assistant(ha, unit):
    entity = "select.schlafzimmer_befehlskennung"
    ha.call("select.select_option", entity, option="schedule_off")
    wait_for(lambda: ha.state(entity)["state"] == "schedule_off")
    ha.call("select.select_option", MODE, option="auto")
    assert one_command(unit)[13] == 1
    ha.call("select.select_option", entity, option="auto")
    wait_for(lambda: ha.state(entity)["state"] == "auto")


def test_filter_reset(ha, unit):
    unit.values[7] = 2
    unit.send_status()
    wait_for(lambda: ha.state("binary_sensor.schlafzimmer_filter_prufen")["state"] == "on")
    ha.call("button.press", "button.schlafzimmer_filterstatus_zurucksetzen")
    assert one_command(unit).hex() == "022000112233445503"
    wait_for(lambda: ha.state("sensor.schlafzimmer_filterstatus")["state"] == "good")


def test_changes_at_the_unit_are_shown(ha, unit):
    """For example after using the infrared remote control."""
    unit.values[0], unit.values[1], unit.values[3], unit.values[6] = 7, 2, 0xFB, 1
    unit.send_status()
    wait_for(lambda: ha.state(MODE)["state"] == "extraction")
    assert float(ha.state("sensor.schlafzimmer_temperatur")["state"]) == -5
    assert ha.state("binary_sensor.schlafzimmer_feuchtealarm")["state"] == "on"


def test_slave_has_no_controls(ha, app):
    slave = FanSimulator(app.unit_port, "AABBCCDDEE02", role=2).connect()
    try:
        wait_for(lambda: ha.state("sensor.folger_temperatur")["state"] == "22")
        names = [e for e in ha.states() if ".folger" in e]
        assert not [e for e in names if e.split(".")[0] in ("fan", "climate", "select", "button")], names
        assert ha.state("sensor.folger_betriebsart_gemeldet")["state"] == "heat_recovery"
    finally:
        slave.disconnect()


def test_oldest_firmware(ha, app):
    unit = FanSimulator(app.unit_port, "AABBCCDDEE01", "0.0.11").connect()
    try:
        wait_for(lambda: ha.state("select.altgeraet_betriebsart")["state"] == "heat_recovery")
        states = ha.states()
        assert states["sensor.altgeraet_signalstarke"]["state"] == "unknown"
        assert "select.altgeraet_dammerungssensor" not in states
        ha.call("fan.turn_off", "fan.altgeraet_luftung")
        assert len(one_command(unit)) == 13
    finally:
        unit.disconnect()


def test_home_assistant_restart(ha, unit):
    ha.stop()
    ha.start()
    wait_for(lambda: ha.state(MODE)["state"] == "heat_recovery", 60)
    assert not unit.commands, "a restart must not send commands"
    ha.call("select.select_option", MODE, option="night")
    assert one_command(unit)[9] == 3


def test_app_stop_makes_entities_unavailable(ha, app, unit):
    app.stop()
    wait_for(lambda: ha.state(MODE)["state"] == "unavailable", 30)
    app.start()
    unit.disconnect()
    unit.connect()
    wait_for(lambda: ha.state(MODE)["state"] != "unavailable", 30)


def test_no_errors_in_the_logs(ha, app):
    """Runs last: Home Assistant logs discovery problems instead of reporting them."""
    text = ha.log.read_text()
    problems = [line for line in text.splitlines() if re.search(r"(WARNING|ERROR).*mqtt", line, re.I) and "disconnect" not in line.lower()]
    assert not problems
    assert " ERROR " not in app.log.read_text()
