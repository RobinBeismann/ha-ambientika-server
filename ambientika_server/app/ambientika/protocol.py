"""Binary protocol between Ambientika Smart units and their control server.

Pure functions only: no sockets, no shared state.

Layout based on the public reverse engineering of sragas/ambientika-local-control,
alexlenk/ambientika-local-control-ha-addon and ambientika-eu/ambientika-local-app (issue 16).
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass, field

MODES = (
    "smart", "auto", "heat_recovery", "night", "away", "surveillance", "timed_extraction",
    "extraction", "intake", "master_slave_flow", "slave_master_flow", "off",
)
FAN_SPEEDS = ("low", "medium", "high", "night")
HUMIDITY_LEVELS = ("dry", "normal", "moist")
LIGHT_LEVELS = ("not_available", "off", "low", "medium")
FILTER_STATES = ("good", "medium", "bad")
ROLES = ("master", "slave_equal_master", "slave_opposite_master", "not_configured")
AIR_QUALITIES = ("very_good", "good", "medium", "poor", "bad")
SCHEDULE_STATES = ("not_available", "off", "on")
# Trailing byte of the 14 byte mode command; "none" sends the 13 byte form.
COMMAND_FLAGS = {"none": None, "not_available": 0, "schedule_off": 1, "schedule_on": 2}


def _name(table: tuple[str, ...], code: int) -> str | None:
    return table[code] if 0 <= code < len(table) else None


def _code(table: tuple[str, ...], name: str | None) -> int:
    if name not in table:
        raise ValueError(f"Invalid value '{name}'")
    return table.index(name)


def _signed(value: int) -> int:
    return value - 256 if value >= 128 else value


def parse_hex(text: str) -> bytes:
    clean = re.sub(r"[\s:-]", "", text)
    if not re.fullmatch(r"([0-9a-fA-F]{2})+", clean):
        raise ValueError("Invalid hex string")
    return bytes.fromhex(clean)


def _round(value: float) -> float:
    """One decimal, a tie goes to the even digit."""
    return round(value * 10) / 10


def dew_point(temperature: float, humidity: float) -> float | None:
    if not 0 < humidity <= 100:
        return None
    g = math.log(humidity / 100) + (17.62 * temperature) / (243.12 + temperature)
    return _round(243.12 * g / (17.62 - g))


def absolute_humidity(temperature: float, humidity: float) -> float | None:
    """Grams of water in a cubic metre of air."""
    if not 0 < humidity <= 100:
        return None
    vapour = 6.112 * math.exp(17.62 * temperature / (243.12 + temperature)) * humidity / 100
    return _round(216.7 * vapour / (273.15 + temperature))


# ---- frames from the units ----


def status_length(firmware: str) -> int:
    """Status length for a radio firmware, or 0 when it is not known."""
    try:
        version = tuple(int(part) for part in firmware.split("."))
    except ValueError:
        return 0
    if version <= (0, 0, 11):
        return 19
    if version >= (1, 1, 13):
        return 22
    if (0, 0, 28) <= version <= (1, 1, 9):
        return 21
    return 0


@dataclass
class FrameReader:
    """Split received bytes into frames.

    TCP keeps no message borders, so frames can arrive glued together or cut in half;
    the incomplete tail waits here for the next chunk.
    """

    serial: str = ""
    status_length: int = 0
    rest: bytes = b""
    junk: bytes = b""

    def feed(self, data: bytes) -> list[bytes]:
        buffer = self.rest + data
        frames: list[bytes] = []
        junk = bytearray()
        pos = 0
        while pos < len(buffer):
            if not self._starts_frame(buffer, pos, self.serial):
                junk.append(buffer[pos])
                pos += 1
                continue
            left = len(buffer) - pos
            if left < 8:
                break
            length = {3: 18, 4: 8}.get(buffer[pos]) or self._resolve_length(buffer, pos)
            if not length or left < length:
                break
            frame = buffer[pos : pos + length]
            frames.append(frame)
            self.serial = self.serial or serial_of(frame)
            if frame[0] == 3:
                self.status_length = status_length(".".join(map(str, frame[8:11])))
            pos += length
        self.rest, self.junk = buffer[pos:], bytes(junk)
        return frames

    @staticmethod
    def _starts_frame(buffer: bytes, pos: int, serial: str) -> bool:
        """Does a (possibly cut off) device frame of this unit start here?"""
        if pos >= len(buffer) or buffer[pos] not in (1, 3, 4):
            return False
        if pos + 1 < len(buffer) and buffer[pos + 1] not in (0x00, 0x20):
            return False
        return not serial or serial.startswith(buffer[pos + 2 : pos + 8].hex().upper())

    def _resolve_length(self, buffer: bytes, pos: int) -> int:
        if buffer[pos + 1] == 0x20:
            return 22
        if self.status_length:
            return self.status_length
        left = len(buffer) - pos
        serial = buffer[pos + 2 : pos + 8].hex().upper()
        for length in (19, 21, 22):
            if left == length or (left >= length + 2 and self._starts_frame(buffer, pos + length, serial)):
                return length
        return 21 if left > 22 else 0


def serial_of(frame: bytes) -> str:
    return frame[2:8].hex().upper()


@dataclass(slots=True)
class Status:
    serial: str
    header: int
    length: int
    operating_mode: str | None
    fan_speed: str | None
    humidity_level: str | None
    temperature: int
    humidity: int
    air_quality: str | None
    humidity_alarm: bool
    filter_status: str | None
    night: bool
    device_role: str | None
    last_operating_mode: str | None
    light_sensor_level: str | None
    signal_strength: int | None
    schedule_state: str | None
    dew_point: float | None = field(init=False)
    absolute_humidity: float | None = field(init=False)

    def __post_init__(self) -> None:
        self.dew_point = dew_point(self.temperature, self.humidity)
        self.absolute_humidity = absolute_humidity(self.temperature, self.humidity)


def parse_status(frame: bytes) -> Status:
    if len(frame) not in (19, 21, 22) or frame[0] != 1:
        raise ValueError(f"Not a status frame ({len(frame)} bytes)")
    modern = len(frame) >= 21
    return Status(
        serial=serial_of(frame),
        header=frame[1],
        length=len(frame),
        operating_mode=_name(MODES, frame[8]),
        fan_speed=_name(FAN_SPEEDS, frame[9]),
        humidity_level=_name(HUMIDITY_LEVELS, frame[10]),
        temperature=_signed(frame[11]),
        humidity=frame[12],
        # The raw value is 1-based; 0 means that the sensor has no reading yet.
        air_quality=_name(AIR_QUALITIES, frame[13] - 1),
        humidity_alarm=frame[14] != 0,
        filter_status=_name(FILTER_STATES, frame[15]),
        night=frame[16] != 0,
        device_role="not_configured" if frame[17] == 0xFF else _name(ROLES, frame[17]),
        last_operating_mode=_name(MODES, frame[18]),
        light_sensor_level=_name(LIGHT_LEVELS, frame[19]) if modern else "not_available",
        signal_strength=_signed(frame[20]) if modern else None,
        schedule_state=_name(SCHEDULE_STATES, frame[21]) if len(frame) == 22 else None,
    )


@dataclass(slots=True)
class Firmware:
    radio: str
    micro: str
    radio_at: str


def parse_firmware(frame: bytes) -> Firmware:
    if len(frame) != 18 or frame[0] != 3:
        raise ValueError(f"Not a firmware frame ({len(frame)} bytes)")
    return Firmware(*(".".join(map(str, part)) for part in (frame[8:11], frame[11:14], frame[14:18])))


@dataclass(slots=True)
class Broadcast:
    """UDP broadcast of a master: what its fan is really doing."""

    zone: int
    coupling: int
    direction: str
    stage: str
    house_id: int


def parse_broadcast(data: bytes) -> Broadcast | None:
    if len(data) != 7 or data[0] != 0x65 or data[1] >> 4 != 3:
        return None
    return Broadcast(
        zone=data[1] & 0x0F,
        coupling=data[2] >> 4,
        direction=("stopped", "extraction", "intake", "unknown")[(data[2] >> 2) & 3],
        stage=("night", "low", "medium", "high")[data[2] & 3],
        house_id=int.from_bytes(data[3:7], "big"),
    )


# ---- frames to the units ----


def _frame(serial: str, header: int, payload: bytes) -> bytes:
    if not re.fullmatch(r"[0-9A-Fa-f]{12}", serial):
        raise ValueError(f"Invalid serial '{serial}'")
    if header not in (0x00, 0x20):
        raise ValueError(f"Invalid header byte {header}")
    return bytes((0x02, header)) + bytes.fromhex(serial) + payload


def mode_command(
    serial: str, operating_mode: str, fan_speed: str, humidity_level: str, light_sensor_level: str, flag: str = "none", header: int = 0
) -> bytes:
    if flag not in COMMAND_FLAGS:
        raise ValueError(f"Invalid command flag '{flag}'")
    payload = bytes((
        0x01, _code(MODES, operating_mode), _code(FAN_SPEEDS, fan_speed),
        _code(HUMIDITY_LEVELS, humidity_level), _code(LIGHT_LEVELS, light_sensor_level),
    ))
    if (value := COMMAND_FLAGS[flag]) is not None:
        payload += bytes((value,))
    return _frame(serial, header, payload)


def filter_reset(serial: str, header: int = 0) -> bytes:
    return _frame(serial, header, b"\x03")


def weather(serial: str, temperature: float, humidity: float, air_quality: int = 1, header: int = 0) -> bytes:
    """Outdoor weather for the Smart mode. Air quality is 1-based; 1 is "very good"."""
    if not (-60 <= temperature <= 70 and 0 <= humidity <= 100 and 1 <= air_quality <= 5):
        raise ValueError("Invalid weather")
    raw = round(temperature * 100).to_bytes(2, "little", signed=True)
    return _frame(serial, header, b"\x04" + raw + bytes((round(humidity), air_quality)))


def setup(serial: str, zone: int, house_id: int, role: str = "master", header: int = 0) -> bytes:
    """Role, zone and house of a unit.

    A master without slaves works on its own, so role master with an otherwise unused zone
    takes a unit out of its native zone. This overwrites the values that the app of the
    manufacturer has stored in the unit.
    """
    if role not in ROLES[:3]:
        raise ValueError(f"Invalid role '{role}'")
    if not (0 <= zone <= 15 and 0 <= house_id <= 0xFFFFFFFF):
        raise ValueError("Invalid zone or house")
    return _frame(serial, header, bytes((0x00, ROLES.index(role), zone)) + house_id.to_bytes(4, "little"))
