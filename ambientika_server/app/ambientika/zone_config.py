"""Settings and zones from the web page: defaults and checks.

Everything that uses the result can rely on all keys being there.
"""

from __future__ import annotations

import math
import re
import uuid
from typing import Any

SPEEDS = ("low", "medium", "high")
# "quiet" is the presence mode; the key kept its first name so that settings and entities stay the same.
PERIODS = ("day", "twilight", "dark", "quiet")
PROGRAMS = ("auto", "pendulum", "off", "manual")

SETTING_DEFAULTS: dict[str, Any] = {
    "light_entity": "sun.sun", "twilight_below": 0, "dark_below": -6,
    "outdoor_temperature_entity": "", "outdoor_humidity_entity": "",
    "half_cycle": 70, "summer_temperature": 23, "min_temperature": 16, "house_id": 0,
    "reconnect_action": "auto", "reconnect_after": 5, "language": "",
    "forecast": False, "weather_entity": "",
}
ZONE_DEFAULTS: dict[str, Any] = {
    "id": "", "name": "", "program": "auto", "quiet_entities": [], "quiet_on_delay": 0, "quiet_off_delay": 0, "light_entity": "",
    "twilight_below": 0, "dark_below": -6, "boost": True, "cooling": True, "air_limit": 1000, "half_cycle": 0,
}
UNIT_DEFAULTS: dict[str, Any] = {
    "serial": "", "humidity_entities": [], "temperature_entity": "", "air_entity": "", "outdoor_temperature_entity": "",
    "outdoor_humidity_entity": "", "humidity_on": 65, "humidity_off": 58,
}
SPEED_DEFAULTS = {"day": "medium", "twilight": "low", "dark": "low", "quiet": "low"}


def entity(text: Any, attribute: str = "") -> str:
    """ "sensor.x" or "weather.home#humidity". Sun and weather keep their values in attributes, so these are filled in."""
    clean = str(text or "").strip().lower()
    if not clean:
        return ""
    if not re.fullmatch(r"[a-z0-9_]+\.[a-z0-9_]+(#[a-z0-9_]+)?", clean):
        raise ValueError(f"Invalid entity '{text}'")
    if clean == "sun.sun":
        return "sun.sun#elevation"
    if attribute and clean.startswith("weather.") and "#" not in clean:
        return f"{clean}#{attribute}"
    return clean


def entities(value: Any) -> list[str]:
    parts = value if isinstance(value, list) else [value]
    names = [entity(name) for part in parts for name in re.split(r"[,;\s]+", str(part or "")) if name]
    return list(dict.fromkeys(names))


def number(value: Any, low: float, high: float, name: str) -> float:
    try:
        if isinstance(value, bool):
            raise ValueError
        result = float(value)
    except (TypeError, ValueError):
        result = math.nan
    if not low <= result <= high:
        raise ValueError(f"{name} must be between {low:g} and {high:g}")
    return result


def _filled(given: dict, defaults: dict) -> dict:
    return {key: default if given.get(key) is None else given[key] for key, default in defaults.items()}


def _list(value: Any) -> list[dict]:
    """PowerShell, in which the first versions were written, could save a list with one entry without brackets."""
    if isinstance(value, dict):
        value = [value]
    return [item for item in value or [] if item is not None]


def _light_limits(part: dict) -> None:
    for key in ("twilight_below", "dark_below"):
        part[key] = number(part[key], -90, 200000, key)
    if part["dark_below"] > part["twilight_below"]:
        raise ValueError("The limit for dark must not be above the one for twilight")


def _settings(given: dict) -> dict:
    s = _filled(given, SETTING_DEFAULTS)
    s["light_entity"] = entity(s["light_entity"])
    s["outdoor_temperature_entity"] = entity(s["outdoor_temperature_entity"], "temperature")
    s["outdoor_humidity_entity"] = entity(s["outdoor_humidity_entity"], "humidity")
    for key, low, high in (("half_cycle", 50, 600), ("summer_temperature", 15, 35), ("min_temperature", 0, 25), ("reconnect_after", 2, 60)):
        s[key] = number(s[key], low, high, key)
    _light_limits(s)
    s["forecast"] = bool(s["forecast"])
    s["weather_entity"] = str(s["weather_entity"]).strip().lower()
    if not re.fullmatch(r"|weather\.[a-z0-9_]+", s["weather_entity"]):
        raise ValueError("The weather service is an entity like weather.home")
    s["language"] = str(s["language"])
    if s["language"] not in ("", "de", "en"):
        raise ValueError("The language is de or en")
    s["reconnect_action"] = str(s["reconnect_action"]).strip().lower()
    if not re.fullmatch(r"|off|auto|script\.[a-z0-9_]+", s["reconnect_action"]):
        raise ValueError("The way to reconnect is auto, off or a script like script.reconnect_unit")
    s["house_id"] = int(number(s["house_id"], 0, 4294967295, "house_id"))
    return s


def _unit(given: dict) -> dict:
    u = _filled(given, UNIT_DEFAULTS)
    u["serial"] = re.sub(r"[:\-]", "", str(u["serial"])).upper()
    if not re.fullmatch(r"[0-9A-F]{12}", u["serial"]):
        raise ValueError(f"Invalid serial '{u['serial']}'")
    u["humidity_entities"] = entities(u["humidity_entities"])
    u["temperature_entity"] = entity(u["temperature_entity"], "temperature")
    u["air_entity"] = entity(u["air_entity"])
    u["outdoor_temperature_entity"] = entity(u["outdoor_temperature_entity"], "temperature")
    u["outdoor_humidity_entity"] = entity(u["outdoor_humidity_entity"], "humidity")
    for key in ("humidity_on", "humidity_off"):
        u[key] = number(u[key], 20, 95, key)
    if u["humidity_off"] >= u["humidity_on"]:
        raise ValueError("Drying must end below the humidity at which it starts")
    wanted = given.get("speeds") or {}
    u["speeds"] = {period: str(wanted.get(period) or SPEED_DEFAULTS[period]) for period in PERIODS}
    for speed in u["speeds"].values():
        if speed not in ("off", *SPEEDS):
            raise ValueError(f"Invalid fan speed '{speed}'")
    return u


def _zone(given: dict) -> dict:
    z = _filled(given, ZONE_DEFAULTS)
    z["name"] = str(z["name"]).strip()
    if not 0 < len(z["name"]) <= 60:
        raise ValueError("Every zone needs a name with up to 60 characters")
    z["id"] = str(z["id"]) or uuid.uuid4().hex[:8]
    if not re.fullmatch(r"[a-z0-9]{1,16}", z["id"]):
        raise ValueError(f"Invalid zone id '{z['id']}'")
    if z["program"] not in PROGRAMS:
        raise ValueError(f"Invalid program '{z['program']}'")
    z["quiet_entities"] = entities(z["quiet_entities"])
    for key in ("quiet_on_delay", "quiet_off_delay"):
        z[key] = number(z[key], 0, 240, key)
    z["light_entity"] = entity(z["light_entity"])
    z["boost"], z["cooling"] = bool(z["boost"]), bool(z["cooling"])
    # 0: as in the general settings
    z["half_cycle"] = number(z["half_cycle"], 0, 600, "half_cycle")
    if 0 < z["half_cycle"] < 50:
        raise ValueError("half_cycle must be between 50 and 600")
    z["air_limit"] = number(z["air_limit"], 400, 5000, "air_limit")
    _light_limits(z)
    z["units"] = [_unit(unit) for unit in _list(given.get("units"))]
    return z


def check(data: dict | None) -> dict:
    """Complete and check settings and zones."""
    data = data or {}
    result = {"settings": _settings(data.get("settings") or {}), "zones": [_zone(zone) for zone in _list(data.get("zones"))]}
    ids, serials = set(), set()
    for zone in result["zones"]:
        if zone["id"] in ids:
            raise ValueError(f"Invalid zone id '{zone['id']}'")
        ids.add(zone["id"])
        for unit in zone["units"]:
            if unit["serial"] in serials:
                raise ValueError(f"{unit['serial']} is used twice")
            serials.add(unit["serial"])
    return result
