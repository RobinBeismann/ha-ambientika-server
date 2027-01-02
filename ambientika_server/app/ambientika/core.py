"""State of the app, and what every other module needs: log, settings of the units, messages for the broker.

Everything runs in one asyncio loop, so nothing here needs a lock.
"""

from __future__ import annotations

import json
import os
import re
from collections import deque
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, Protocol

from . import zone_config
from .decision import Memory, Outlook
from .protocol import COMMAND_FLAGS, ROLES, Broadcast, Firmware, Status
from .texts import TEXTS

LOG_LEVELS = {"debug": 0, "info": 1, "warning": 2, "error": 3}
LONG_AGO = datetime(1, 1, 1, tzinfo=UTC)
DEFAULTS: dict[str, Any] = {
    "mqtt_host": "", "mqtt_port": 1883, "mqtt_username": "", "mqtt_password": "",
    "base_topic": "ambientika", "discovery_prefix": "homeassistant", "language": "de",
    "silent_commands": True, "devices": [], "stale_timeout": 100, "command_delay_ms": 300,
    "weather_temperature_entity": "", "weather_humidity_entity": "",
    "enable_raw_commands": False, "log_level": "info",
    "dns_enabled": False, "dns_redirect_ip": "", "dns_upstream": "", "dns_name": "app.ambientika.eu", "dns_port": 53,
    "device_port": 11000, "web_port": 8099, "air_port": 45000, "setup_delay": 60,
    "cloud_username": "", "cloud_password": "", "cloud_url": "https://app.ambientika.eu:4521",
    "data_path": "/data", "supervisor_token": "", "supervisor_url": "http://supervisor",
}


def utcnow() -> datetime:
    return datetime.now(UTC)


def iso(time: datetime | None) -> str | None:
    return None if time is None else time.astimezone(UTC).isoformat().replace("+00:00", "Z")


def clean_serial(text: Any) -> str:
    return re.sub(r"[^0-9A-Fa-f]", "", str(text or "")).upper()


def load_options(path: str = "/data/options.json", environment: dict[str, str] | None = None) -> dict[str, Any]:
    """Home Assistant writes the options to /data/options.json; the tests use AMBIENTIKA_* variables."""
    environment = dict(os.environ) if environment is None else environment
    options: dict[str, Any] = {}
    if Path(path).is_file():
        options = json.loads(Path(path).read_text("utf-8"))
    for name, text in environment.items():
        if not name.startswith("AMBIENTIKA_"):
            continue
        key = name.removeprefix("AMBIENTIKA_").lower()
        default = DEFAULTS.get(key)
        if isinstance(default, bool):
            options[key] = text.lower() in ("true", "1", "yes")
        elif isinstance(default, int):
            options[key] = int(text)
        elif isinstance(default, list):
            options[key] = json.loads(text)
        else:
            options[key] = text
    if token := environment.get("SUPERVISOR_TOKEN"):
        options["supervisor_token"] = token
    for name in ("DEVICE_PORT", "WEB_PORT", "DNS_PORT", "AIR_PORT"):
        if text := environment.get(name):
            options[name.lower()] = int(text)
    return options


class Connection(Protocol):
    """What the app needs of an asyncio.StreamWriter."""

    def write(self, data: bytes) -> None: ...

    def is_closing(self) -> bool: ...


@dataclass
class Target:
    """Last command of a zone for one unit."""

    mode: str
    speed: str
    at: datetime
    tries: int = 0


@dataclass
class Device:
    """One unit that has been connected."""

    serial: str
    name: str
    header: int = 0
    status: Status | None = None
    firmware: Firmware | None = None
    connection: Connection | None = None
    address: str | None = None
    online: bool = False
    last_seen: datetime = LONG_AGO
    last_speed: str = "low"
    pending: dict[str, str] | None = None
    pending_since: datetime = LONG_AGO
    awaiting: str | None = None
    awaiting_since: datetime = LONG_AGO
    light_sensor: bool = False
    announced: tuple | None = None
    weather_sent: datetime = LONG_AGO
    room: dict | None = None
    target: Target | None = None
    setup_next: datetime = LONG_AGO

    @property
    def is_master(self) -> bool:
        return self.status is not None and self.status.device_role == "master"


@dataclass
class Air:
    """Latest broadcast of one zone number."""

    data: Broadcast
    address: str
    time: datetime
    since: datetime


@dataclass
class ZoneRun:
    """What a zone does at the moment."""

    light_since: datetime
    present_since: datetime
    memory: Memory = field(default_factory=Memory)
    light: str = "day"
    light_new: str | None = None
    quiet: bool = False
    present: bool | None = None
    reason: str = "starting"
    period: str = "day"
    extract: list[str] = field(default_factory=list)
    rooms: list[dict] = field(default_factory=list)
    text: str = ""
    shown: str = ""


@dataclass
class Values:
    """Entities of Home Assistant, read with one request."""

    data: dict[str, Any]
    time: datetime


@dataclass
class Forecast:
    entity: str
    hours: list[dict]  # time, temperature, absolute
    time: datetime
    error: str = ""


@dataclass
class Lost:
    """Attempts to bring back a missing unit."""

    tries: int = 0
    next: datetime | None = None
    last: datetime | None = None
    result: str = ""


@dataclass
class Message:
    topic: str
    payload: str
    retain: bool = True


class App:
    def __init__(self, options: dict[str, Any] | None = None) -> None:
        self.config = DEFAULTS | {key: value for key, value in (options or {}).items() if value is not None}
        self.devices: dict[str, Device] = {}
        self.lines: deque[str] = deque(maxlen=200)
        self.outbox: deque[Message] = deque()
        self.settings: dict[str, dict[str, str]] = {}
        self.cloud: dict[str, dict[str, str]] = {}
        self.cloud_next = LONG_AGO
        self.weather: tuple[float, float, datetime] | None = None
        self.air: dict[int, Air] = {}
        self.air_status = "off"
        self.runs: dict[str, ZoneRun] = {}
        self.values: Values | None = None
        self.values_next = LONG_AGO
        self.values_error = ""
        self.forecast: Forecast | None = None
        self.forecast_next = LONG_AGO
        self.outlook: Outlook | None = None
        self.outdoor: dict[str, Any] = {"temperature": None, "humidity": None, "absolute": None}
        self.lost: dict[str, Lost] = {}
        self.warned: set[str] = set()
        self.mqtt_status = "not connected"
        self.mqtt_online = False
        self.dns_status = "off"
        self.heartbeat = LONG_AGO
        self.started = utcnow()
        self.zone_config = self._load_zones()

    # ---- log ----

    def log(self, message: str, level: str = "info") -> None:
        if LOG_LEVELS[level] < LOG_LEVELS.get(self.config["log_level"], 1):
            return
        line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {level.upper():<7} {message}"
        print(line, flush=True)
        self.lines.append(line)

    def warn_once(self, key: str, message: str) -> None:
        if key not in self.warned:
            self.warned.add(key)
            self.log(message, "warning")

    # ---- files ----

    def read_file(self, name: str) -> dict[str, Any]:
        """Content of a file in the data folder; empty if there is none."""
        path = Path(self.config["data_path"], name)
        data = json.loads(path.read_text("utf-8-sig")) if path.is_file() else {}
        if not isinstance(data, dict):
            raise ValueError(f"unexpected content in {name}")
        return data

    def write_file(self, name: str, data: Any) -> None:
        path = Path(self.config["data_path"], name)
        part = path.with_name(f"{name}.tmp")
        part.write_text(json.dumps(data, ensure_ascii=False, indent=2), "utf-8")
        part.replace(path)

    def _load_zones(self) -> dict:
        try:
            data = zone_config.check(self.read_file("zones.json"))
        except (OSError, ValueError, TypeError, AttributeError) as error:
            self.log(f"Zones could not be read: {error}", "error")
            data = zone_config.check(None)
        # Outdoor sensors of the options stay valid until the web page names others.
        for kind in ("temperature", "humidity"):
            if not data["settings"][f"outdoor_{kind}_entity"]:
                try:
                    data["settings"][f"outdoor_{kind}_entity"] = zone_config.entity(self.config[f"weather_{kind}_entity"], kind)
                except ValueError as error:
                    self.log(str(error), "warning")
        return data

    def load_settings(self) -> None:
        """Settings of the units, and the names from the cloud if a login is given."""
        try:
            self.settings = self.read_file("settings.json")
        except (OSError, ValueError) as error:
            self.log(f"Settings could not be read: {error}", "warning")
        if self.config["cloud_username"]:
            try:
                self.cloud = self.read_file("cloud.json")
            except (OSError, ValueError) as error:
                self.log(f"Saved cloud names could not be read: {error}", "warning")

    # ---- settings of the units ----

    def unit_setting(self, serial: str, name: str) -> str:
        """Value from the web page first, then from the cloud of the manufacturer, then from the options."""
        saved = self.settings.get(serial) or {}
        if name in saved:
            return _text(saved[name])
        if value := (self.cloud.get(serial) or {}).get(name):
            return _text(value)
        for entry in self.config["devices"]:
            if entry and name in entry and clean_serial(entry.get("serial")) == serial:
                return _text(entry[name])
        return ""

    def unit_name(self, serial: str) -> str:
        return self.unit_setting(serial, "name") or f"Ambientika {serial[6:]}"

    def save_unit_settings(self, serial: str, values: dict[str, Any]) -> None:
        """Check and save command_flag, name, master (serial of the master that a slave follows, empty for
        none), air_zone (own zone number) and the native role and zone from before."""
        clean = {key: _checked(serial, key, _text(value).strip()) for key, value in values.items()}
        new = dict(self.settings.get(serial) or {}) | clean
        # An empty name goes back to the one from the cloud or the options.
        if not new.get("name"):
            new.pop("name", None)
        self.settings[serial] = new
        try:
            self.write_file("settings.json", self.settings)
        except OSError as error:
            self.log(f"Settings could not be saved: {error}", "warning")

    def command_flag(self, device: Device) -> str:
        """ "auto" uses the schedule flag only for units that are known to understand 14 byte commands."""
        flag = self.unit_setting(device.serial, "command_flag")
        if flag and flag != "auto":
            return flag
        if device.status is None or device.status.length < 22:
            return "none"
        return "schedule_on" if self.config["silent_commands"] else "schedule_off"

    # ---- zones ----

    @property
    def zones(self) -> list[dict]:
        return self.zone_config["zones"]

    @property
    def zone_settings(self) -> dict:
        return self.zone_config["settings"]

    def unit_zone(self, serial: str) -> tuple[dict, dict] | tuple[None, None]:
        """The zone and the entry of a unit."""
        for zone in self.zones:
            for unit in zone["units"]:
                if unit["serial"] == serial:
                    return zone, unit
        return None, None

    def is_managed(self, serial: str) -> bool:
        """Is the unit controlled by its zone, and not by hand?"""
        zone, _ = self.unit_zone(serial)
        return zone is not None and zone["program"] != "manual"

    def unit_air(self, serial: str) -> Air | None:
        """Latest broadcast of a unit that has its own zone number."""
        number = self.unit_setting(serial, "air_zone")
        air = self.air.get(int(number)) if number else None
        return air if air and utcnow() - air.time <= timedelta(seconds=90) else None

    @property
    def language(self) -> str:
        """Setting of the web page, otherwise the option of the app."""
        language = self.zone_settings["language"] or self.config["language"]
        return language if language in TEXTS else "en"

    def status_text(self, zone: dict, unit: dict | None = None) -> str:
        """One sentence: what a zone, or one unit of it, does and why."""
        texts = TEXTS[self.language]
        run = self.runs.get(zone["id"])
        if not run:
            return texts["starting"]
        key = run.reason
        if unit and zone["program"] not in ("off", "manual") and unit["speeds"][run.period] == "off":
            key = "wish_off"
        names = ", ".join(self.unit_name(serial) for serial in run.extract)
        text = f"{texts[key].replace('{0}', names)} · {texts['now'].replace('{0}', texts[f'period_{run.period}'])}"
        # Home Assistant takes at most 255 characters as a state.
        return text[:255]

    # ---- broker ----

    def publish(self, topic: str, payload: str | dict | None, *, absolute: bool = False) -> None:
        """Put a message into the outbox. Nothing as payload removes a retained message.

        Without a connection nothing is queued: everything is published again after connecting.
        """
        if not self.mqtt_online:
            return
        if isinstance(payload, dict):
            payload = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        self.outbox.append(Message(topic if absolute else f"{self.config['base_topic']}/{topic}", payload or ""))


def _text(value: Any) -> str:
    return "" if value is None else str(value)


def _checked(serial: str, key: str, value: str) -> str:
    match key:
        case "command_flag":
            if value != "auto" and value not in COMMAND_FLAGS:
                raise ValueError(f"Invalid command flag '{value}'")
        case "name":
            if len(value) > 60:
                raise ValueError("The name can have up to 60 characters")
        case "master":
            value = re.sub(r"[:\-]", "", value).upper()
            if value and not re.fullmatch(r"[0-9A-F]{12}", value):
                raise ValueError(f"Invalid serial '{value}'")
            if value == serial:
                raise ValueError("A unit cannot follow itself")
        case "air_zone" | "native_zone":
            if not re.fullmatch(r"([0-9]|1[0-5])?", value):
                raise ValueError("A zone number goes from 0 to 15")
        case "native_role":
            if value and value not in ROLES:
                raise ValueError(f"Invalid role '{value}'")
        case _:
            raise ValueError(f"Unknown setting '{key}'")
    return value
