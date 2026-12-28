"""The running app with simulated units, without Home Assistant."""

import time

import pytest
import requests
from conftest import App, wait_for
from fan_simulator import FanSimulator


def last(unit, count=1):
    wait_for(lambda: len(unit.commands) >= count, 5, "command at the unit")
    return unit.commands[-1]


def test_unit_connects_and_reports(app, fan):
    unit = app.unit(fan.serial)
    assert unit["name"] == "Schlafzimmer" and unit["master"]
    state = unit["state"]
    assert (state["temperature"], state["humidity"], state["signal_strength"]) == (22, 48, -48)
    assert state["radio_firmware"] == "1.1.14"


def test_command_carries_schedule_flag(app, fan):
    assert app.post(fan.serial, "command", {"operating_mode": "night"}).ok
    assert last(fan).hex() == "0220001122334455010300010202"
    wait_for(lambda: app.unit(fan.serial)["state"]["operating_mode"] == "night")


@pytest.mark.parametrize(("flag", "length", "byte"), [("none", 13, None), ("not_available", 14, 0), ("schedule_off", 14, 1), ("schedule_on", 14, 2)])
def test_beep_test_sends_every_flag(app, fan, flag, length, byte):
    assert app.post(fan.serial, "test", {"flag": flag}).ok
    frame = last(fan)
    assert len(frame) == length and frame[9] == 2
    if byte is not None:
        assert frame[13] == byte


@pytest.mark.parametrize("generation", ["0.0.28", "0.0.11"])
def test_older_units(app, generation):
    unit = FanSimulator(app.unit_port, "AABBCCDDEE01", generation).connect()
    try:
        wait_for(lambda: app.unit(unit.serial)["state"]["radio_firmware"] == generation)
        assert app.post(unit.serial, "command", {"operating_mode": "auto"}).ok
        frame = last(unit)
        assert len(frame) == 13 and frame[1] == 0
        wait_for(lambda: app.unit(unit.serial)["state"]["operating_mode"] == "auto")
    finally:
        unit.disconnect()


def test_frame_split_over_several_packets(app, fan):
    fan.values[3] = 25
    frame = fan.status_frame()
    for part in (frame[:5], frame[5:13], frame[13:]):
        fan.sock.sendall(part)
        time.sleep(0.15)
    wait_for(lambda: app.unit(fan.serial)["state"]["temperature"] == 25)


def test_connection_survives_silence_longer_than_podes_default(app, fan):
    """Units talk every 30 s, which is exactly Pode's default request timeout."""
    time.sleep(36)
    assert app.unit(fan.serial)["online"]
    app.post(fan.serial, "command", {"operating_mode": "night"})
    assert last(fan)[9] == 3


def test_reconnect_uses_the_new_connection(app, fan):
    fan.disconnect()
    fan.connect()
    time.sleep(0.5)
    app.post(fan.serial, "command", {"operating_mode": "auto"})
    assert last(fan)[9] == 1


def test_eight_units_at_once(app):
    units = [FanSimulator(app.unit_port, f"0200000000{i:02X}").connect() for i in range(8)]
    try:
        for unit in units:
            wait_for(lambda u=unit: app.unit(u.serial)["online"])
        for i, unit in enumerate(units):
            assert app.post(unit.serial, "command", {"operating_mode": "night" if i % 2 else "auto"}).ok
        for i, unit in enumerate(units):
            assert last(unit)[9] == (3 if i % 2 else 1)
            assert len(unit.commands) == 1
    finally:
        for unit in units:
            unit.disconnect()


def test_garbage_and_port_scans_do_no_harm(app, fan):
    import socket

    for data in (b"", b"GET / HTTP/1.1\r\n\r\n", bytes(range(256)) * 20):
        with socket.create_connection(("127.0.0.1", app.unit_port), 5) as s:
            s.sendall(data)
    time.sleep(1)
    app.post(fan.serial, "command", {"operating_mode": "night"})
    assert last(fan)[9] == 3


def test_api_refuses_wrong_requests(app, fan):
    assert app.post("FFFFFFFFFFFF", "command", {"power": "on"}).status_code == 404
    assert app.post(fan.serial, "command", {"operating_mode": "x"}).status_code == 400
    assert app.post(fan.serial, "raw", {"hex": "00"}).status_code == 400
    assert app.post(fan.serial, "nothing").status_code == 400
    form = requests.post(f"{app.url}/api/devices/{fan.serial}/command", data={"power": "off"}, timeout=5)
    assert form.status_code == 415
    time.sleep(0.6)
    assert not fan.commands


def test_web_page(app):
    page = requests.get(app.url + "/", timeout=5)
    assert page.ok and "text/html" in page.headers["Content-Type"] and "Ambientika Server" in page.text


def test_broker_restart(app, broker, fan):
    broker.stop()
    wait_for(lambda: app.state()["mqtt"].startswith("not connected"), 15)
    app.post(fan.serial, "command", {"operating_mode": "night"})
    assert last(fan)[9] == 3, "units must be controllable without a broker"
    broker.start()
    wait_for(lambda: app.state()["mqtt"].startswith("connected"), 20)


def test_flag_survives_a_restart(tmp_path, broker):
    app = App(tmp_path, broker, base_topic="second")
    app.start()
    try:
        unit = FanSimulator(app.unit_port, "AABBCCDDEE09").connect()
        wait_for(lambda: app.unit(unit.serial)["online"])
        assert app.post(unit.serial, "settings", {"command_flag": "not_available"}).ok
        unit.disconnect()
        app.stop()
        app.start()
        unit.connect()
        wait_for(lambda: app.unit(unit.serial)["active_flag"] == "not_available")
        unit.disconnect()
    finally:
        app.stop()
    assert "ERROR" not in app.log.read_text()


def test_every_control_of_the_web_page(app, fan):
    """Same requests as the page sends, one after the other."""
    steps = [
        ({"fan_speed": "high"}, (2, 2, 1, 2)), ({"operating_mode": "auto"}, (1, 2, 1, 2)), ({"humidity_level": "moist"}, (1, 2, 2, 2)),
        ({"light_sensor_level": "off"}, (1, 2, 2, 1)), ({"power": "off"}, (11, 2, 2, 1)), ({"power": "on"}, (1, 2, 2, 1)),
    ]
    for count, (data, codes) in enumerate(steps, 1):
        assert app.post(fan.serial, "command", data).ok
        assert tuple(last(fan, count)[9:13]) == codes, data
        speeds = ["low", "medium", "high"]
        wait_for(lambda c=codes: (s := app.unit(fan.serial)["state"])["operating_mode"] == app.state()["modes"][c[0]] and s["fan_speed"] == speeds[c[1]])


def test_group_and_name(app, fan):
    slave = FanSimulator(app.unit_port, "AABBCCDDEE02", role=2).connect()
    try:
        wait_for(lambda: app.unit(slave.serial)["online"])
        assert app.unit(slave.serial)["follows"] == ""
        assert app.post(slave.serial, "settings", {"master": fan.serial}).ok
        assert app.unit(slave.serial)["follows"] == fan.serial
        assert app.post(slave.serial, "settings", {"master": slave.serial}).status_code == 400
        assert app.post(slave.serial, "settings", {"master": ""}).ok
    finally:
        slave.disconnect()
