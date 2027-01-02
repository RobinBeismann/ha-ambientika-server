"""Units: what they send, and the commands for them."""

from __future__ import annotations

import math
from datetime import timedelta
from typing import Any

from . import protocol, sensors
from .core import App, Connection, Device, utcnow
from .discovery import unit_entities
from .protocol import FrameReader, Status
from .zone_config import SPEEDS

# Settings that the official app offers in each mode; all other modes take none.
MODE_SETTINGS: dict[str, tuple[str, ...]] = {
    "smart": ("light_sensor_level",),
    "auto": ("humidity_level", "light_sensor_level"),
    "heat_recovery": ("fan_speed",),
    "surveillance": ("humidity_level",),
    "extraction": ("fan_speed",),
    "intake": ("fan_speed",),
    "master_slave_flow": ("fan_speed",),
    "slave_master_flow": ("fan_speed",),
}
HUMIDITY_PERCENT = {"dry": 40, "normal": 60, "moist": 75}
COMMAND_FIELDS: dict[str, tuple[str, ...]] = {
    "power": ("on", "off"),
    "fan_speed": SPEEDS,
    "operating_mode": protocol.MODES,
    "humidity_level": protocol.HUMIDITY_LEVELS,
    "light_sensor_level": protocol.LIGHT_LEVELS[1:],
}


class UnitError(Exception):
    """A command is not possible; the text is for the user."""


# ---- sending ----


def send_frame(app: App, device: Device, frame: bytes) -> None:
    if not device.online or device.connection is None:
        raise UnitError(f"{device.name} is not connected")
    try:
        if device.connection.is_closing():
            raise ConnectionError("connection closed")
        device.connection.write(frame)
    except OSError as error:
        set_offline(app, device, f"sending failed: {error}")
        raise UnitError(f"{device.name}: sending failed") from error
    app.log(f"-> {device.serial} {frame.hex()}", "debug")


def set_offline(app: App, device: Device, reason: str) -> None:
    if not device.online:
        return
    device.online = False
    device.connection = None
    app.log(f"{device.name} ({device.serial}) offline: {reason}", "warning")
    app.publish(f"{device.serial}/availability", "offline")


# ---- receiving ----


def receive(app: App, reader: FrameReader, data: bytes, connection: Connection, address: str) -> None:
    """Handle one received chunk of a connection."""
    frames = reader.feed(data)
    if reader.junk:
        app.log(f"Unknown bytes from {address}: {reader.junk[:48].hex()}", "warning")
    for frame in frames:
        serial = protocol.serial_of(frame)
        app.log(f"<- {serial} {frame.hex()}", "debug")
        device = app.devices.get(serial)
        if device is None:
            device = app.devices[serial] = Device(serial, app.unit_name(serial))
        device.header = frame[1]
        device.last_seen = utcnow()
        device.address = address
        if device.connection is not connection:
            device.connection = connection
            app.log(f"{device.name} ({serial}) connected from {address}")
        match frame[0]:
            case 1:
                update_status(app, device, protocol.parse_status(frame))
            case 3:
                firmware = device.firmware = protocol.parse_firmware(frame)
                app.log(f"{device.name}: radio {firmware.radio}, micro {firmware.micro}, AT {firmware.radio_at}")
                publish_state(app, device)
            case 4 if device.online:
                _send_weather(app, device)


def update_status(app: App, device: Device, status: Status) -> None:
    was_online = device.online
    device.status = status
    device.online = True
    if status.fan_speed in SPEEDS:
        device.last_speed = status.fan_speed
    if device.awaiting and device.awaiting == status.operating_mode:
        app.log(f"{device.name}: {status.operating_mode} confirmed")
        device.awaiting = None
    if status.light_sensor_level not in (None, "not_available"):
        device.light_sensor = True
    sensors.update_own_value(app, device)
    if device.announced != _announce_key(app, device):
        publish_discovery(app, device)
    if not was_online:
        app.publish(f"{device.serial}/availability", "online")
    publish_state(app, device)


def _send_weather(app: App, device: Device) -> None:
    now = utcnow()
    if app.weather is None or now - app.weather[2] > timedelta(hours=3):
        return
    # Units ask every few seconds; one answer per minute is enough.
    if now - device.weather_sent < timedelta(seconds=60):
        return
    device.weather_sent = now
    try:
        send_frame(app, device, protocol.weather(device.serial, app.weather[0], app.weather[1], header=device.header))
    except (UnitError, ValueError) as error:
        app.log(str(error), "warning")


def check_health(app: App) -> None:
    """Notice units that went silent and commands that were never confirmed."""
    now = utcnow()
    limit = app.config["stale_timeout"]
    for device in app.devices.values():
        if device.online and (now - device.last_seen).total_seconds() > limit:
            set_offline(app, device, f"no data for {limit} s")
        if device.awaiting and now - device.awaiting_since > timedelta(seconds=45):
            app.log(f"{device.name} did not confirm mode {device.awaiting}", "warning")
            device.awaiting = None


# ---- commands ----


def _takes(mode: str | None, setting: str) -> bool:
    return setting in MODE_SETTINGS.get(mode or "", ())


def humidity_level(percent: float) -> str:
    """Closest of the three levels; a tie goes to the drier one."""
    if not math.isfinite(percent):
        raise ValueError(f"Invalid humidity {percent}")
    return min(HUMIDITY_PERCENT, key=lambda level: abs(HUMIDITY_PERCENT[level] - percent))


def plan(device: Device, fields: dict[str, str]) -> dict[str, Any] | None:
    """Turn requested changes into the complete state a unit expects.

    Fields: power (on/off), operating_mode, fan_speed, humidity_level, light_sensor_level.
    Returns nothing when there is nothing to send.
    """
    fields = dict(fields)
    status = device.status
    current = status.operating_mode
    speed, mode = fields.get("fan_speed"), fields.get("operating_mode")
    explicit = bool(mode)
    if fields.get("power") == "off":
        mode, explicit = "off", True
    if not mode:
        mode = current
        if current == "off" and (speed or fields.get("power") == "on"):
            last = status.last_operating_mode
            mode = last if last and last != "off" else "heat_recovery"
        # A speed needs a mode that accepts one.
        if speed and not _takes(mode, "fan_speed"):
            mode = "heat_recovery"
    if not mode:
        raise UnitError("the current mode of the unit is unknown")
    for name in ("fan_speed", "humidity_level", "light_sensor_level"):
        if fields.get(name) and not _takes(mode, name):
            if not explicit:
                raise UnitError(f"{name} cannot be changed in mode {mode}")
            del fields[name]
    speed = fields.get("fan_speed")
    result = {
        "operating_mode": mode,
        "fan_speed": speed or (status.fan_speed if status.fan_speed in SPEEDS else device.last_speed),
        "humidity_level": fields.get("humidity_level") or ("normal" if mode == "away" and explicit else status.humidity_level or "normal"),
        "light_sensor_level": fields.get("light_sensor_level")
        or ("off" if status.length == 19 or not status.light_sensor_level else status.light_sensor_level),
    }
    # Repeating a state would only make the unit beep.
    same = (
        mode == current
        and result["humidity_level"] == status.humidity_level
        and (not speed or speed == status.fan_speed)
        and (not fields.get("light_sensor_level") or result["light_sensor_level"] == status.light_sensor_level)
    )
    return None if same else result


def _check_by_hand(app: App, device: Device) -> None:
    if app.is_managed(device.serial):
        raise UnitError(f"{device.name} is controlled by its zone; set the zone to manual first")


def add_command(app: App, device: Device, fields: dict[str, str]) -> None:
    """Collect changes for a moment, so that several of them become one command."""
    for name, value in fields.items():
        if name not in COMMAND_FIELDS:
            raise UnitError(f"Unknown field '{name}'")
        if value not in COMMAND_FIELDS[name]:
            raise UnitError(f"Invalid value '{value}' for {name}")
    if not device.online:
        raise UnitError(f"{device.name} is not connected")
    if not device.is_master:
        raise UnitError(f"{device.name} is a slave and follows its master")
    _check_by_hand(app, device)
    if device.pending is None:
        device.pending, device.pending_since = {}, utcnow()
    # The last of several contradicting power/mode requests wins.
    if "operating_mode" in fields:
        device.pending.pop("power", None)
    if fields.get("power") == "off":
        device.pending.clear()
    elif device.pending.get("power") == "off":
        del device.pending["power"]
    device.pending.update(fields)


def send_pending(app: App, *, force: bool = False) -> None:
    """Send the collected commands of all units whose waiting time is over."""
    wait = timedelta(milliseconds=app.config["command_delay_ms"])
    for device in app.devices.values():
        if device.pending is None or (not force and utcnow() - device.pending_since < wait):
            continue
        fields, device.pending = device.pending, None
        try:
            if command := plan(device, fields):
                _send_command(app, device, command, app.command_flag(device))
            else:
                publish_state(app, device)
        except (UnitError, ValueError) as error:
            app.log(f"{device.name}: command refused: {error}", "warning")
            # Home Assistant goes back to the real value.
            if device.online:
                publish_state(app, device)


def _send_command(app: App, device: Device, command: dict[str, Any], flag: str) -> None:
    send_frame(app, device, protocol.mode_command(device.serial, **command, flag=flag, header=device.header))
    device.awaiting, device.awaiting_since = command["operating_mode"], utcnow()
    app.log(f"{device.name}: sent {command['operating_mode']}, speed {command['fan_speed']}, flag {flag}")


def send_test(app: App, device: Device, flag: str, operating_mode: str = "") -> None:
    """Repeat the current state with a given flag, to find out which one does not beep."""
    if not device.is_master:
        raise UnitError(f"{device.name} is not a connected master")
    _check_by_hand(app, device)
    status = device.status
    mode = operating_mode or status.operating_mode
    command = plan(device, {"operating_mode": mode}) or {
        "operating_mode": mode,
        "humidity_level": status.humidity_level,
        "fan_speed": status.fan_speed if status.fan_speed in SPEEDS else device.last_speed,
        "light_sensor_level": "off" if status.length == 19 else status.light_sensor_level,
    }
    _send_command(app, device, command, flag)


def reset_filter(app: App, device: Device) -> None:
    if not device.is_master:
        raise UnitError(f"{device.name} is not a connected master")
    send_frame(app, device, protocol.filter_reset(device.serial, device.header))
    app.log(f"{device.name}: filter reset sent")


# ---- settings ----


def change_settings(app: App, serial: str, values: dict[str, Any]) -> None:
    app.save_unit_settings(serial, values)
    if device := app.devices.get(serial):
        update_name(app, device)
        publish_state(app, device)


def update_name(app: App, device: Device) -> None:
    """Take over a changed name and tell Home Assistant."""
    name = app.unit_name(device.serial)
    if name != device.name:
        device.name = name
        publish_discovery(app, device)


# ---- Home Assistant ----


def state_payload(app: App, device: Device) -> dict[str, Any]:
    s = device.status
    on = s.operating_mode != "off"
    air = app.unit_air(device.serial)
    zone, unit = app.unit_zone(device.serial)

    def switch(value: bool) -> str:
        return "ON" if value else "OFF"

    payload = {
        "power": switch(on),
        "operating_mode": s.operating_mode,
        "last_operating_mode": s.last_operating_mode,
        "speed_step": 1 + SPEEDS.index(s.fan_speed) if _takes(s.operating_mode, "fan_speed") and s.fan_speed in SPEEDS else None,
        "fan_preset": "night" if s.operating_mode == "night" else None,
        "hvac_mode": "fan_only" if on else "off",
        "climate_preset": s.operating_mode if on else None,
        "fan_speed": s.fan_speed,
        "humidity_level": s.humidity_level,
        "target_humidity": HUMIDITY_PERCENT.get(s.humidity_level),
        "light_sensor_level": s.light_sensor_level,
        "temperature": s.temperature,
        "humidity": s.humidity,
        "dew_point": s.dew_point,
        "absolute_humidity": s.absolute_humidity,
        "air_quality": s.air_quality,
        "filter_status": s.filter_status,
        "filter_problem": switch(s.filter_status != "good"),
        "humidity_alarm": switch(s.humidity_alarm),
        "night": switch(s.night),
        "schedule": None if s.schedule_state is None else switch(s.schedule_state == "on"),
        "signal_strength": s.signal_strength,
        "device_role": s.device_role,
        "radio_firmware": device.firmware.radio if device.firmware else None,
        "micro_firmware": device.firmware.micro if device.firmware else None,
        "radio_at_firmware": device.firmware.radio_at if device.firmware else None,
        "command_flag": app.unit_setting(device.serial, "command_flag") or "auto",
        "address": device.address,
        "airflow": air.data.direction if air else None,
        "status_text": app.status_text(zone, unit) if zone else None,
    }
    if unit:
        payload |= {f"speed_{period}": speed for period, speed in unit["speeds"].items()}
    return payload


def publish_state(app: App, device: Device) -> None:
    if device.status:
        app.publish(f"{device.serial}/state", state_payload(app, device))


def _announce_key(app: App, device: Device) -> tuple:
    """Everything that decides which entities a unit has."""
    return (
        device.status.device_role, device.light_sensor, app.is_managed(device.serial),
        app.unit_zone(device.serial)[0] is not None, app.unit_setting(device.serial, "air_zone") != "",
    )


def publish_discovery(app: App, device: Device) -> None:
    if device.status is None or not app.mqtt_online:
        return
    for topic, payload in unit_entities(app, device).items():
        app.publish(topic, payload, absolute=True)
    device.announced = _announce_key(app, device)
