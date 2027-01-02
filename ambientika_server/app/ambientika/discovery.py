"""Entities for the MQTT discovery of Home Assistant."""

from __future__ import annotations

from typing import Any

from . import VERSION
from .core import App, Device
from .protocol import AIR_QUALITIES, COMMAND_FLAGS, FAN_SPEEDS, FILTER_STATES, HUMIDITY_LEVELS, MODES, ROLES
from .texts import REASONS
from .zone_config import PROGRAMS, SPEEDS


def _value(key: str) -> str:
    return f"{{{{ value_json.{key} }}}}"


def unit_entities(app: App, device: Device) -> dict[str, dict | None]:
    """Discovery topic -> configuration for one unit. Nothing removes an entity again."""
    serial = device.serial
    base = f"{app.config['base_topic']}/{serial}"
    state, command = f"{base}/state", f"{base}/set"
    managed = app.is_managed(serial)
    # Units in an own zone are controlled there and not by hand.
    by_hand = device.is_master and not managed
    wanted = {
        "always": True, "by_hand": by_hand, "master": device.is_master, "managed": managed,
        "zoned": app.unit_zone(serial)[0] is not None, "own": app.unit_setting(serial, "air_zone") != "",
        "twilight": by_hand and device.light_sensor,
    }
    info = {
        "identifiers": [f"ambientika_{serial}"], "name": device.name, "manufacturer": "Südwind", "model": "Ambientika Smart",
        "serial_number": serial, "connections": [["mac", ":".join(serial[i : i + 2] for i in range(0, 12, 2)).lower()]],
    }
    if device.firmware:
        info["sw_version"] = device.firmware.micro
    availability = [{"topic": f"{app.config['base_topic']}/bridge/status"}, {"topic": f"{base}/availability"}]
    wishes = ["off", *SPEEDS]
    diagnostic = {"entity_category": "diagnostic"}
    hidden = diagnostic | {"enabled_by_default": False}

    def measured(device_class: str, unit: str) -> dict[str, str]:
        return {"device_class": device_class, "unit_of_measurement": unit, "state_class": "measurement"}

    def one_of(options: tuple[str, ...], **extra: Any) -> dict[str, Any]:
        return {"device_class": "enum", "options": list(options)} | extra

    def choice(key: str, options: Any, icon: str, **extra: Any) -> dict[str, Any]:
        return {"options": list(options), "icon": icon, "command_topic": f"{command}/{key}"} | extra

    # platform, key, German name, English name, condition, configuration
    entities: list[tuple[str, str, str | None, str | None, str, dict[str, Any]]] = [
        ("climate", "climate", None, None, "by_hand", {
            "modes": ["off", "fan_only"], "mode_state_topic": state, "mode_state_template": _value("hvac_mode"),
            "mode_command_topic": f"{command}/hvac_mode",
            "preset_modes": [mode for mode in MODES if mode != "off"], "preset_mode_state_topic": state,
            "preset_mode_value_template": _value("climate_preset"), "preset_mode_command_topic": f"{command}/operating_mode",
            "fan_modes": list(FAN_SPEEDS), "fan_mode_state_topic": state, "fan_mode_state_template": _value("fan_speed"),
            "fan_mode_command_topic": f"{command}/fan_speed",
            "current_temperature_topic": state, "current_temperature_template": _value("temperature"),
            "current_humidity_topic": state, "current_humidity_template": _value("humidity"),
            "target_humidity_state_topic": state, "target_humidity_state_template": _value("target_humidity"),
            "target_humidity_command_topic": f"{command}/target_humidity",
            "min_humidity": 40, "max_humidity": 75, "temperature_unit": "C",
        }),
        ("fan", "ventilation", "Lüftung", "Ventilation", "by_hand", {
            "state_topic": state, "state_value_template": _value("power"), "command_topic": f"{command}/power",
            "percentage_state_topic": state, "percentage_value_template": _value("speed_step"),
            "percentage_command_topic": f"{command}/speed_step", "speed_range_min": 1, "speed_range_max": 3,
            "preset_modes": ["night"], "preset_mode_state_topic": state, "preset_mode_value_template": _value("fan_preset"),
            "preset_mode_command_topic": f"{command}/operating_mode",
        }),
        ("select", "operating_mode", "Betriebsart", "Operating mode", "by_hand", choice("operating_mode", MODES, "mdi:hvac")),
        ("select", "humidity_level", "Feuchteziel", "Humidity target", "by_hand", choice("humidity_level", HUMIDITY_LEVELS, "mdi:water-percent")),
        ("select", "light_sensor_level", "Dämmerungssensor", "Twilight sensor", "twilight",
         choice("light_sensor_level", ("off", "low", "medium"), "mdi:theme-light-dark")),
        ("select", "command_flag", "Befehlskennung", "Command flag", "master",
         choice("command_flag", ("auto", *COMMAND_FLAGS), "mdi:volume-off", entity_category="config")),
        ("button", "reset_filter", "Filterstatus zurücksetzen", "Reset filter status", "master",
         {"icon": "mdi:air-filter", "command_topic": f"{command}/reset_filter"}),
        ("sensor", "temperature", "Temperatur", "Temperature", "always", measured("temperature", "°C")),
        ("sensor", "humidity", "Luftfeuchtigkeit", "Humidity", "always", measured("humidity", "%")),
        ("sensor", "dew_point", "Taupunkt", "Dew point", "always", measured("temperature", "°C")),
        ("sensor", "absolute_humidity", "Absolute Feuchte", "Absolute humidity", "always", measured("absolute_humidity", "g/m³")),
        ("sensor", "air_quality", "Luftqualität", "Air quality", "always", one_of(AIR_QUALITIES, icon="mdi:air-filter")),
        ("sensor", "filter_status", "Filterstatus", "Filter status", "always", one_of(FILTER_STATES, icon="mdi:air-filter")),
        ("sensor", "fan_speed", "Lüfterstufe", "Fan speed", "always", one_of(FAN_SPEEDS, icon="mdi:fan")),
        ("sensor", "operating_mode_reported", "Betriebsart (gemeldet)", "Operating mode (reported)", "always",
         one_of(MODES, value_template=_value("operating_mode"), enabled_by_default=not by_hand)),
        ("sensor", "last_operating_mode", "Letzte Betriebsart", "Last operating mode", "always", one_of(MODES, **hidden)),
        ("sensor", "signal_strength", "Signalstärke", "Signal strength", "always", measured("signal_strength", "dBm") | diagnostic),
        ("sensor", "device_role", "Geräterolle", "Device role", "always", one_of(ROLES, **diagnostic)),
        ("sensor", "radio_firmware", "Funk-Firmware", "Radio firmware", "always", hidden),
        ("sensor", "micro_firmware", "Controller-Firmware", "Controller firmware", "always", hidden),
        ("sensor", "radio_at_firmware", "Funk-AT-Firmware", "Radio AT firmware", "always", hidden),
        ("sensor", "status_text", "Status", "Status", "zoned", {"icon": "mdi:text-box-outline"}),
        ("sensor", "airflow", "Luftrichtung", "Airflow", "own",
         one_of(("stopped", "extraction", "intake", "unknown"), icon="mdi:swap-horizontal")),
        ("select", "speed_day", "Wunschstufe Tag", "Wanted speed by day", "managed",
         choice("speed_day", wishes, "mdi:weather-sunny", entity_category="config")),
        ("select", "speed_twilight", "Wunschstufe Dämmerung", "Wanted speed at twilight", "managed",
         choice("speed_twilight", wishes, "mdi:weather-sunset", entity_category="config")),
        ("select", "speed_dark", "Wunschstufe Nacht", "Wanted speed at night", "managed",
         choice("speed_dark", wishes, "mdi:weather-night", entity_category="config")),
        ("select", "speed_quiet", "Wunschstufe Anwesenheit", "Wanted speed in presence mode", "managed",
         choice("speed_quiet", wishes, "mdi:account-check", entity_category="config")),
        ("binary_sensor", "power", "Eingeschaltet", "Power", "always", {"device_class": "power"}),
        ("binary_sensor", "humidity_alarm", "Feuchtealarm", "Humidity alarm", "always", {"device_class": "problem"}),
        ("binary_sensor", "filter_problem", "Filter prüfen", "Check filter", "always", {"device_class": "problem"}),
        ("binary_sensor", "night", "Nacht erkannt", "Night detected", "always", {"icon": "mdi:weather-night"}),
        ("binary_sensor", "schedule", "Zeitplan", "Schedule", "always", {"icon": "mdi:calendar-clock"} | diagnostic),
        ("binary_sensor", "connection", "Lokale Verbindung", "Local connection", "always", {
            "device_class": "connectivity", "state_topic": f"{base}/availability", "payload_on": "online", "payload_off": "offline",
        } | diagnostic),
    ]
    result: dict[str, dict | None] = {}
    for platform, key, german, english, condition, extra in entities:
        topic = f"{app.config['discovery_prefix']}/{platform}/ambientika_{serial}/{key}/config"
        if not wanted[condition]:
            result[topic] = None
            continue
        payload = {
            "name": german if app.language == "de" else english,
            "unique_id": f"ambientika_{serial}_{key}",
            "device": info,
            # The connection itself must stay visible while the unit is away.
            "availability": availability[:1] if key == "connection" else availability,
            "availability_mode": "all",
            "origin": {"name": "Ambientika Server", "sw_version": VERSION, "support_url": "https://github.com/RobinBeismann/ha-ambientika-server"},
        }
        if platform in ("select", "sensor", "binary_sensor"):
            payload["state_topic"] = state
            if key != "connection":
                payload["value_template"] = _value(key)
        result[topic] = payload | extra
    return result


def zone_entities(app: App, zone: dict) -> dict[str, dict]:
    german = app.language == "de"
    key = f"zone_{zone['id']}"
    base = f"{app.config['base_topic']}/{key}"
    entities: list[tuple[str, str, str, str, dict[str, Any]]] = [
        ("select", "program", "Programm", "Program", {"options": list(PROGRAMS), "icon": "mdi:hvac", "command_topic": f"{base}/set/program"}),
        ("sensor", "status_text", "Status", "Status", {"icon": "mdi:text-box-outline"}),
        ("sensor", "reason", "Aktueller Betrieb", "Current operation",
         {"device_class": "enum", "options": list(REASONS), "icon": "mdi:information-outline"}),
        ("sensor", "light", "Tageszeit", "Time of day",
         {"device_class": "enum", "options": ["day", "twilight", "dark"], "icon": "mdi:theme-light-dark"}),
        ("binary_sensor", "quiet", "Anwesenheitsmodus", "Presence mode", {"icon": "mdi:account-check"}),
    ]
    return {
        f"{app.config['discovery_prefix']}/{platform}/ambientika_{key}/{name}/config": {
            "name": de if german else en,
            "unique_id": f"ambientika_{key}_{name}",
            "state_topic": f"{base}/state",
            "value_template": _value(name),
            "device": {
                "identifiers": [f"ambientika_{key}"], "manufacturer": "Ambientika Server",
                "name": f"{'Lüftungszone' if german else 'Ventilation zone'} {zone['name']}",
            },
            "availability_topic": f"{app.config['base_topic']}/bridge/status",
        } | extra
        for platform, name, de, en, extra in entities
    }
