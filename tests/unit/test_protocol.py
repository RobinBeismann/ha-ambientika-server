"""Frames, compared with recordings that other projects have published."""

import json
import random

import pytest
from ambientika import protocol as p
from conftest import ROOT

KNOWN = json.loads((ROOT / "tests/fixtures/known_frames.json").read_text("utf-8"))
FIRMWARE = "032000112233445501010e01010e02040200"
NEW = "0120001122334455020001163000000000000202d001"
OLD = "0100abcdefabcdef010201143702010000000103c3"
LEGACY = "0100aabbccddeeff0301011b35000000010003"


def read(text, reader=None):
    return (reader or p.FrameReader()).feed(p.parse_hex(text))


def by_name(frame):
    return frame["name"]


@pytest.mark.parametrize("frame", [f for f in KNOWN["frames"] if f["name"].startswith("status")], ids=by_name)
def test_published_status(frame):
    status = p.parse_status(p.parse_hex(frame["hex"]))
    assert {key: getattr(status, key) for key in frame["expect"]} == frame["expect"]


@pytest.mark.parametrize("frame", [f for f in KNOWN["frames"] if f["name"].startswith("firmware")], ids=by_name)
def test_published_firmware(frame):
    firmware = p.parse_firmware(p.parse_hex(frame["hex"]))
    assert {key: getattr(firmware, key) for key in frame["expect"]} == frame["expect"]


@pytest.mark.parametrize("command", KNOWN["commands"], ids=by_name)
def test_published_command(command):
    frame = p.mode_command(
        command["serial"], command["mode"], command["speed"], command["humidity"], command["light"], command["flag"], command["header"]
    )
    assert frame == p.parse_hex(command["hex"])


@pytest.mark.parametrize("frame", KNOWN["frames"], ids=by_name)
def test_published_frame_is_exactly_one(frame):
    reader = p.FrameReader()
    assert len(read(frame["hex"], reader)) == 1 and not reader.rest and not reader.junk


@pytest.mark.parametrize(("data", "count", "size"), [(FIRMWARE + NEW + NEW, 3, 22), (OLD * 2, 2, 21), (LEGACY * 3, 3, 19)])
def test_glued_frames_are_split(data, count, size):
    reader = p.FrameReader()
    frames = read(data, reader)
    assert len(frames) == count and len(frames[-1]) == size and not reader.junk


def test_same_frames_wherever_the_stream_is_cut():
    data = bytes.fromhex(FIRMWARE + NEW + "0420001122334455" + NEW)
    for cut in range(1, len(data)):
        reader = p.FrameReader()
        assert len(reader.feed(data[:cut]) + reader.feed(data[cut:])) == 4, cut
        assert not reader.rest


def test_stream_byte_by_byte():
    reader = p.FrameReader()
    assert sum(len(reader.feed(bytes((byte,)))) for byte in bytes.fromhex(FIRMWARE + NEW + NEW)) == 3


def test_unknown_bytes_are_skipped():
    reader = p.FrameReader("001122334455")
    assert len(read("ff0102" + NEW, reader)) == 1 and reader.junk.hex() == "ff0102"


def test_frame_of_another_unit_is_ignored():
    assert read(OLD, p.FrameReader("001122334455")) == []


def test_random_data():
    source = random.Random(1)
    for _ in range(2000):
        reader = p.FrameReader()
        for frame in reader.feed(source.randbytes(source.randrange(80))):
            if frame[0] == 1:
                p.parse_status(frame)
        assert len(reader.rest) < 25


@pytest.mark.parametrize(
    ("version", "length"),
    [("0.0.11", 19), ("0.0.21", 0), ("0.0.28", 21), ("1.1.9", 21), ("1.1.13", 22), ("1.1.14", 22), ("2.0.0", 22), ("", 0), ("x", 0)],
)
def test_status_length_of_firmware(version, length):
    assert p.status_length(version) == length


def changed(**bytes_at):
    frame = bytearray.fromhex(NEW)
    for position, value in bytes_at.items():
        frame[int(position[1:])] = value
    return p.parse_status(bytes(frame))


def test_negative_temperature():
    assert changed(_11=0xFB).temperature == -5


def test_unknown_codes_are_empty():
    status = changed(_8=99, _9=9, _21=7)
    assert (status.operating_mode, status.fan_speed, status.schedule_state) == (None, None, None)


def test_every_operating_mode():
    assert len(p.MODES) == 12
    assert tuple(changed(_8=code).operating_mode for code in range(12)) == p.MODES


@pytest.mark.parametrize("parse", [p.parse_status, p.parse_firmware])
def test_other_lengths_are_refused(parse):
    with pytest.raises(ValueError, match="Not a"):
        parse(b"\x01\x00\x01")


def test_humidity_calculations():
    assert p.dew_point(20, 50) == 9.3 and p.absolute_humidity(20, 50) == 8.6
    assert p.dew_point(20, 0) is None and p.absolute_humidity(20, 120) is None


@pytest.mark.parametrize(("flag", "last"), [("none", None), ("not_available", 0), ("schedule_off", 1), ("schedule_on", 2)])
def test_command_flags(flag, last):
    frame = p.mode_command("001122334455", "night", "low", "normal", "off", flag, 0x20)
    assert len(frame) == (13 if last is None else 14)
    assert last is None or frame[13] == last


@pytest.mark.parametrize(
    "change", [{"operating_mode": "turbo"}, {"fan_speed": "max"}, {"fan_speed": None}, {"flag": "x"}, {"serial": "12"}, {"header": 5}]
)
def test_invalid_commands_are_refused(change):
    values = {"serial": "001122334455", "operating_mode": "night", "fan_speed": "low", "humidity_level": "normal", "light_sensor_level": "off"}
    with pytest.raises(ValueError, match="Invalid"):
        p.mode_command(**values | change)


def test_documented_frames():
    assert p.filter_reset("AABBCCDDEEFF").hex() == "0200aabbccddeeff03"
    assert p.weather("AABBCCDDEEFF", 17.12, 89).hex() == "0200aabbccddeeff04b0065901"
    assert p.weather("AABBCCDDEEFF", -5, 80).hex() == "0200aabbccddeeff040cfe5001"
    assert p.setup("8813BF1650E0", 0, 12048).hex() == "02008813bf1650e0000000102f0000"
    assert p.setup("8813BF1650E0", 3, 4294967295, "slave_opposite_master", 0x20).hex() == "02208813bf1650e0000203ffffffff"


@pytest.mark.parametrize("text", ["abc", "zz", ""])
def test_broken_hex_text(text):
    with pytest.raises(ValueError, match="Invalid hex"):
        p.parse_hex(text)


def test_broadcast():
    assert p.parse_broadcast(bytes.fromhex("653328000012ab")) == p.Broadcast(3, 2, "intake", "night", 4779)
    assert p.parse_broadcast(b"\x01\x02\x03") is None
    assert p.parse_broadcast(bytes.fromhex("664328000012ab")) is None
