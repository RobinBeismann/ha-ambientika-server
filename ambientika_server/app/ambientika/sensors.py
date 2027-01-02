"""Values of rooms and of the outdoor air: entities of Home Assistant, the units themselves and the forecast."""

from __future__ import annotations

import math
from datetime import UTC, datetime, timedelta
from typing import Any

from .core import App, Device, Forecast, Values, utcnow
from .decision import Outlook
from .http import RequestError, home_assistant, template
from .protocol import absolute_humidity

READ_EVERY = timedelta(seconds=10)
ON = ("on", "true", "home", "occupied", "detected", "1")


# ---- reading from Home Assistant ----


async def read_values(app: App) -> None:
    """Read all configured entities with one request."""
    if not app.config["supervisor_token"] or utcnow() < app.values_next:
        return
    app.values_next = utcnow() + READ_EVERY
    if not app.zones:
        return
    try:
        values = await template(app, values_template(app), 8)
        if not isinstance(values, dict):
            raise RequestError("unexpected answer")
    except RequestError as error:
        if str(error) != app.values_error:
            app.log(f"Sensors from Home Assistant not available: {error}", "warning")
            app.values_error = str(error)
        return
    app.values = Values(values, utcnow())
    if app.values_error:
        app.log("Sensors from Home Assistant available again")
        app.values_error = ""


def values_template(app: App) -> str:
    settings = app.zone_settings
    names = [settings["light_entity"], settings["outdoor_temperature_entity"], settings["outdoor_humidity_entity"]]
    for zone in app.zones:
        names += [zone["light_entity"], *zone["quiet_entities"]]
        for unit in zone["units"]:
            names += unit["humidity_entities"]
            names += [unit[key] for key in ("temperature_entity", "air_entity", "outdoor_temperature_entity", "outdoor_humidity_entity")]
    names = [name for name in dict.fromkeys(names) if name]
    # The names were checked by zone_config.entity, so they cannot break out of the template.
    parts = []
    for name in names:
        entity, _, attribute = name.partition("#")
        parts.append(f"'{name}': state_attr('{entity}', '{attribute}')" if attribute else f"'{name}': states('{entity}')")
    # Units of measurement, to notice a humidity sensor in the field for the temperature.
    units = [f"'{name}': state_attr('{name}', 'unit_of_measurement')" for name in names if "#" not in name]
    parts.append(f"'units': {{{', '.join(units)}}}")
    # The first weather service of Home Assistant, for everybody who has not chosen an outdoor sensor.
    parts += [
        f"'weather#{name}': states.weather | sort(attribute='entity_id') | map(attribute='attributes.{name}')"
        " | select('number') | first | default(none)"
        for name in ("temperature", "humidity")
    ]
    return f"{{{{ {{{', '.join(parts)}}} | to_json }}}}"


async def list_entities(app: App) -> list[list[str]]:
    """Entities for the input fields of the web page: id, name and device class."""
    domains = (
        "sensor", "binary_sensor", "input_boolean", "input_number", "input_select", "person", "weather", "sun",
        "switch", "schedule", "light", "group", "device_tracker",
    )
    answer = await template(
        app,
        f"{{% set ns = namespace(l=[]) %}}{{% for s in states if s.domain in {list(domains)} %}}"
        "{% set ns.l = ns.l + [[s.entity_id, s.name, s.attributes.device_class | default('', true)]] %}{% endfor %}{{ ns.l | to_json }}",
    )
    return answer if isinstance(answer, list) else []


# ---- single values ----


def value(app: App, entity: str) -> Any:
    """Raw state, or nothing when the entity is missing, unavailable or older than 5 minutes."""
    if not entity or app.values is None or utcnow() - app.values.time > timedelta(minutes=5):
        return None
    result = app.values.data.get(entity)
    return None if str(result).lower() in ("", "unknown", "unavailable", "none") else result


def to_number(raw: Any) -> float | None:
    try:
        result = float(raw)
    except (TypeError, ValueError):
        return None
    return result if math.isfinite(result) and not isinstance(raw, bool) else None


def number(app: App, entity: str, kind: str = "") -> float | None:
    """A state as number. kind is temperature or humidity; sensors that measure something else are refused."""
    raw = value(app, entity)
    if raw is None:
        return None
    unit = str((app.values.data.get("units") or {}).get(entity) or "")
    if (kind == "temperature" and unit == "%") or (kind == "humidity" and unit.startswith("°")):
        app.warn_once(f"{entity}/{kind}", f"{entity} measures {unit} and is not used as {kind}")
        return None
    return to_number(raw)


def light(app: App, zone: dict) -> str | None:
    """day, twilight or dark from the height of the sun, a brightness, or an on/off sensor. Nothing without a value."""
    source = zone if zone["light_entity"] else app.zone_settings
    raw = value(app, source["light_entity"])
    if raw is None:
        return None
    text = str(raw)
    if text.lower() in ("on", "true"):
        return "day"
    if text.lower() in ("off", "false"):
        return "dark"
    if text in ("day", "twilight", "dark"):
        return text
    level = to_number(raw)
    if level is None:
        return None
    if level < source["dark_below"]:
        return "dark"
    return "twilight" if level < source["twilight_below"] else "day"


def anybody_present(app: App, zone: dict) -> bool | None:
    """One sensor is enough, whatever the others say. Nothing before the first values have been read."""
    if app.values is None:
        return None
    return any(str(value(app, entity)).lower() in ON for entity in zone["quiet_entities"])


# ---- rooms and outdoor air ----


def update_own_value(app: App, device: Device) -> None:
    """The sensors of a unit sit in the air stream. Only air that leaves the room tells something about
    the room; fresh air from outside would look like a dry or wet room."""
    s = device.status
    if not s.humidity:
        return
    now = utcnow()
    if air := app.unit_air(device.serial):
        good = air.data.direction == "extraction" and now - air.since >= timedelta(seconds=15)
    else:
        good = s.operating_mode == "extraction" and device.target is not None and now - device.target.at >= timedelta(seconds=25)
    if good or s.operating_mode == "off" or device.room is None:
        device.room = {"humidity": float(s.humidity), "temperature": float(s.temperature), "air_quality": s.air_quality, "time": now}


def outdoor(app: App, unit: dict | None = None) -> dict[str, Any]:
    """Outdoor air for one unit, or without a unit the general one: sensor of the unit entry, then the
    general sensor, then the weather service of Home Assistant. The units have no outdoor sensor: even
    after hours of intake their only sensor shows a mix with room air."""
    result: dict[str, Any] = {"temperature": None, "humidity": None, "absolute": None, "temperature_source": "none", "humidity_source": "none"}
    for name in ("temperature", "humidity"):
        key = f"outdoor_{name}_entity"
        sources = [("own", unit[key])] if unit else []
        sources += [("general", app.zone_settings[key]), ("weather", f"weather#{name}")]
        for source, entity in sources:
            level = number(app, entity, name)
            if level is None or (name == "humidity" and not 0 < level <= 100):
                continue
            result[name], result[f"{name}_source"] = level, source
            break
    if result["temperature"] is not None and result["humidity"] is not None:
        result["absolute"] = absolute_humidity(result["temperature"], result["humidity"])
    return result


def room(app: App, unit: dict) -> dict[str, Any]:
    """Values of the room of one unit: Home Assistant first, otherwise the sensors of the unit."""
    device = app.devices.get(unit["serial"])
    own = device.room if device and utcnow() - device.last_seen < timedelta(minutes=10) else None
    result: dict[str, Any] = {
        "serial": unit["serial"], "humidity_on": unit["humidity_on"], "humidity_off": unit["humidity_off"],
        "humidity": None, "temperature": None, "absolute": None, "air": None, "source": "none",
        "outdoor": outdoor(app, unit),
    }
    levels = [number(app, entity, "humidity") for entity in unit["humidity_entities"]]
    levels = [level for level in levels if level is not None and 0 < level <= 100]
    if levels:
        result["humidity"], result["source"] = max(levels), "home_assistant"
    elif own:
        result["humidity"], result["source"] = own["humidity"], "unit"
    result["temperature"] = number(app, unit["temperature_entity"], "temperature")
    if result["temperature"] is None and own:
        result["temperature"] = own["temperature"]
    if result["humidity"] is not None and result["temperature"] is not None:
        result["absolute"] = absolute_humidity(result["temperature"], result["humidity"])
    result["air"] = number(app, unit["air_entity"])
    # Without a CO2 sensor the unit only knows levels; "poor" and "bad" count as above every limit.
    if result["air"] is None and own and own["air_quality"] in ("poor", "bad"):
        result["air"] = 99999
    return result


# ---- forecast ----


async def read_forecast(app: App) -> None:
    """Hourly forecast of a weather service of Home Assistant, every 30 minutes."""
    if not app.zone_settings["forecast"]:
        app.forecast = None
        return
    if not app.config["supervisor_token"] or utcnow() < app.forecast_next:
        return
    app.forecast_next = utcnow() + timedelta(minutes=5)
    entity = app.zone_settings["weather_entity"]
    try:
        if not entity:
            entity = str(await template(app, "{{ states.weather | map(attribute='entity_id') | sort | first | default('') }}")).strip()
            if not entity:
                raise RequestError("there is no weather service")
        answer = await home_assistant(app, "services/weather/get_forecasts?return_response", {"entity_id": entity, "type": "hourly"})
        hours = forecast_hours(answer, entity)
        if len(hours) < 12:
            raise RequestError(f"{entity} has no hourly forecast with temperature and humidity")
    except RequestError as error:
        text = str(error) if not entity or entity in str(error) else f"{entity}: {error}"
        before = app.forecast
        if not before or before.error != text:
            app.log(f"Weather forecast not available: {text}", "warning")
        app.forecast = Forecast(entity, before.hours if before else [], before.time if before else datetime.min.replace(tzinfo=UTC), text)
        return
    app.forecast = Forecast(entity, hours, utcnow())
    app.forecast_next = utcnow() + timedelta(minutes=30)


def forecast_hours(answer: Any, entity: str) -> list[dict]:
    hours = []
    try:
        for hour in answer["service_response"][entity]["forecast"]:
            temperature, humidity = to_number(hour.get("temperature")), to_number(hour.get("humidity"))
            if temperature is None or humidity is None or not 0 < humidity <= 100:
                continue
            time = datetime.fromisoformat(hour["datetime"])
            time = time if time.tzinfo else time.replace(tzinfo=UTC)
            hours.append({"time": time, "temperature": temperature, "absolute": absolute_humidity(temperature, humidity)})
    except (KeyError, TypeError, ValueError, AttributeError) as error:
        raise RequestError(f"{entity}: unexpected forecast") from error
    return hours


def outlook(app: App, now: datetime) -> Outlook | None:
    """The next 24 hours. Nothing without a forecast, or when it is older than 6 hours."""
    forecast = app.forecast
    if not app.zone_settings["forecast"] or not forecast or now - forecast.time > timedelta(hours=6):
        return None
    hours = [hour for hour in forecast.hours if now - timedelta(hours=1) < hour["time"] <= now + timedelta(hours=24)]
    if len(hours) < 12:
        return None
    return Outlook(max(hour["temperature"] for hour in hours), [hour["absolute"] for hour in hours])
