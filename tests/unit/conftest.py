"""Helpers for the unit tests: a state without broker, fake connections, and short ways to write frames."""

import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "ambientika_server/app"))

from ambientika import mqtt, units, zones
from ambientika.core import App, Values, utcnow
from ambientika.protocol import FrameReader

UNIT = "001122334455"
BATH, OFFICE, THIRD = "AA0000000001", "AA0000000002", "AA0000000003"


class FakeConnection:
    def __init__(self, fail=""):
        self.sent, self.fail = [], fail

    def is_closing(self):
        return self.fail == "closed"

    def write(self, data):
        if self.fail == "error":
            raise BrokenPipeError("broken pipe")
        self.sent.append(data.hex())


def status_frame(serial=UNIT, mode=2, speed=0, level=1, temperature=22, humidity=48, filter=0, role=0, last=1, light=2, schedule=1, length=22, header=0x20):
    values = (mode, speed, level, temperature, humidity, 1, 0, filter, 0, role, last, light, 0xD0, schedule)
    return (bytes((1, header)) + bytes.fromhex(serial) + bytes(values))[:length]


def receive(app, data, connection=None, reader=None):
    """Data of a unit. A new connection unless one is given."""
    connection = connection or FakeConnection()
    units.receive(app, reader or FrameReader(), bytes.fromhex(data) if isinstance(data, str) else data, connection, "10.0.0.5")
    return connection


def connect(app, connection=None, **status):
    """Connect a unit with this status. Returns the device and its connection."""
    connection = receive(app, status_frame(**status), connection)
    return app.devices[status.get("serial", UNIT)], connection


def flush(app):
    """All waiting messages for the broker: topic -> payload."""
    messages = {message.topic: message.payload for message in app.outbox}
    app.outbox.clear()
    return messages


def say(app, field, payload, *, retain=False, serial=UNIT, force=True):
    """Command from Home Assistant."""
    mqtt.handle(app, f"ambientika/{serial}/set/{field}", str(payload), retain)
    if force:
        units.send_pending(app, force=True)


def zone_data(zone=None, settings=None):
    """Bathroom and office in one zone."""
    return {"settings": settings or {}, "zones": [{
        "id": "z1", "name": "Bad und Büro", "units": [
            {"serial": BATH, "humidity_entities": "sensor.bath", "speeds": {"day": "medium", "twilight": "low", "dark": "low", "quiet": "off"}},
            {"serial": OFFICE, "humidity_entities": ["sensor.office", "sensor.hall"], "temperature_entity": "sensor.office_t",
             "speeds": {"day": "high", "twilight": "medium", "dark": "low", "quiet": "low"}},
        ],
    } | (zone or {})]}


@pytest.fixture
def new_app(tmp_path):
    def create(**options):
        app = App({"data_path": str(tmp_path), "log_level": "error"} | options)
        app.mqtt_online = True
        return app

    return create


@pytest.fixture
def app(new_app):
    return new_app()


@pytest.fixture
def zone_app(new_app):
    """App with the zone of zone_data and these values of Home Assistant."""

    def create(zone=None, values=None, settings=None):
        app = new_app(setup_delay=0)
        zones.set_config(app, zone_data(zone, settings))
        app.values = Values(dict(values or {}), utcnow())
        return app

    return create


@pytest.fixture
def known():
    return json.loads((ROOT / "tests/fixtures/known_frames.json").read_text("utf-8"))
