"""Own zones: control of the units, and their place in Home Assistant."""

from __future__ import annotations

import copy
import json
from datetime import datetime, timedelta
from typing import Any

from . import protocol, sensors, zone_config
from .core import LONG_AGO, App, Device, Target, ZoneRun, utcnow
from .decision import decide, unit_target
from .discovery import zone_entities
from .units import UnitError, change_settings, publish_discovery, publish_state, send_frame
from .zone_config import SPEEDS

# ---- configuration ----


def set_config(app: App, data: dict) -> None:
    """Replace, save and announce the whole configuration."""
    new = zone_config.check(data)
    old = app.zone_config
    new["settings"]["house_id"] = new["settings"]["house_id"] or old["settings"]["house_id"]
    app.write_file("zones.json", new)
    app.zone_config = new
    app.values_next = app.forecast_next = LONG_AGO
    kept = {zone["id"] for zone in new["zones"]}
    for zone in old["zones"]:
        if zone["id"] not in kept:
            for topic in zone_entities(app, zone):
                app.publish(topic, None, absolute=True)
            app.runs.pop(zone["id"], None)
    # Units that are no longer controlled must not keep blowing in one direction.
    still = {unit["serial"] for zone in new["zones"] if zone["program"] != "manual" for unit in zone["units"]}
    for zone in old["zones"]:
        if zone["program"] != "manual":
            for unit in zone["units"]:
                if unit["serial"] not in still:
                    _own_rhythm(app, unit["serial"])
    for zone in new["zones"]:
        publish_zone(app, zone, announce=True)
    for device in app.devices.values():
        publish_discovery(app, device)
        publish_state(app, device)


def set_program(app: App, zone_id: str, program: str) -> None:
    data = copy.deepcopy(app.zone_config)
    for zone in data["zones"]:
        if zone["id"] == zone_id:
            zone["program"] = program
            return set_config(app, data)
    raise ValueError("unknown zone")


def set_speed(app: App, serial: str, period: str, speed: str) -> None:
    """Change the wanted speed of a unit for one period."""
    data = copy.deepcopy(app.zone_config)
    for zone in data["zones"]:
        for unit in zone["units"]:
            if unit["serial"] == serial:
                if period not in unit["speeds"]:
                    raise ValueError(f"unknown period '{period}'")
                if not speed:
                    raise ValueError("Invalid fan speed ''")
                unit["speeds"][period] = speed
                return set_config(app, data)
    raise ValueError("unknown unit")


# ---- control ----


def update(app: App, now: datetime | None = None) -> None:
    """One step for all zones; called twice a second."""
    now = now or utcnow()
    app.outdoor = sensors.outdoor(app)
    app.outlook = sensors.outlook(app, now)
    for zone in app.zones:
        run = app.runs.get(zone["id"])
        if run is None:
            run = app.runs[zone["id"]] = ZoneRun(light_since=now, present_since=now)
        _update_period(app, zone, run, now)
        run.rooms = [sensors.room(app, unit) for unit in zone["units"]]
        decision = decide(zone, app.zone_settings, run.rooms, run.memory, now, app.outlook)
        if run.reason != decision.reason:
            out = ", ".join(app.unit_name(serial) for serial in decision.extract)
            app.log(f"Zone {zone['name']}: {decision.reason}{f', out: {out}' if out else ''}")
            run.reason = decision.reason
        run.extract = list(decision.extract)
        # Everything the text depends on; the units show it as well.
        text = app.status_text(zone)
        if run.text != text:
            run.text = text
            for unit in zone["units"]:
                if device := app.devices.get(unit["serial"]):
                    publish_state(app, device)
        if zone["program"] != "manual":
            half_cycle = zone["half_cycle"] or app.zone_settings["half_cycle"]
            for index, unit in enumerate(zone["units"]):
                device = app.devices.get(unit["serial"])
                if device is None or not device.online or device.status is None:
                    continue
                try:
                    if not device.is_master or app.unit_setting(unit["serial"], "air_zone") == "":
                        _make_standalone(app, device)
                    else:
                        mode, speed = unit_target(decision, zone, unit, index, run.period, half_cycle, now)
                        _send_target(app, device, mode, speed, now)
                except (UnitError, ValueError) as error:
                    app.log(f"Zone {zone['name']}: {error}", "warning")
        publish_zone(app, zone)


def _update_period(app: App, zone: dict, run: ZoneRun, now: datetime) -> None:
    light = sensors.light(app, zone)
    # A cloud or a lamp must not change the speed for a few seconds.
    if light != run.light_new:
        if run.light_new is None and light:
            run.light = light
        run.light_new, run.light_since = light, now
    elif light and light != run.light and now - run.light_since >= timedelta(seconds=60):
        run.light = light
    present = sensors.anybody_present(app, zone)
    # Both delays count from the last change; the first value after a start counts at once.
    if present is not None and present != run.present:
        if run.present is None:
            run.quiet = present
        run.present, run.present_since = present, now
    delay = timedelta(minutes=zone["quiet_on_delay"] if present else zone["quiet_off_delay"])
    if not zone["quiet_entities"]:
        run.quiet = False
    elif present is not None and now - run.present_since >= delay:
        run.quiet = present
    run.period = "quiet" if run.quiet else run.light


def _send_target(app: App, device: Device, mode: str, speed: str, now: datetime, *, always: bool = False) -> None:
    """Send a target once, and again when the unit does not take it over."""
    s, last = device.status, device.target
    same = last is not None and (last.mode, last.speed) == (mode, speed)
    if not always and s.operating_mode == mode and (mode == "off" or s.fan_speed == speed):
        if same:
            last.tries = 0
        else:
            device.target = Target(mode, speed, now)
        return
    tries = last.tries if same else 0
    if same and (now - last.at).total_seconds() < min(300, 10 * 2 ** (tries - 1)):
        return
    device.target = Target(mode, speed, now, tries + 1)
    if tries == 3:
        app.log(f"{device.name} does not take over {mode}/{speed}", "warning")
    send_frame(app, device, protocol.mode_command(device.serial, mode, speed, "moist", "off", app.command_flag(device), device.header))


def _own_rhythm(app: App, serial: str) -> None:
    """Let a unit reverse on its own, instead of blowing in one direction until somebody notices."""
    device = app.devices.get(serial)
    if device is None or not device.online or not device.is_master:
        return
    # The last status can be older than the last command.
    one_way = ("intake", "extraction")
    if device.status.operating_mode not in one_way and (device.target is None or device.target.mode not in one_way):
        return
    speed = device.status.fan_speed if device.status.fan_speed in SPEEDS else "low"
    try:
        _send_target(app, device, "heat_recovery", speed, utcnow(), always=True)
    except UnitError as error:
        app.log(str(error), "warning")


def hand_over(app: App) -> None:
    """The app ends: all units work on their own again."""
    for zone in app.zones:
        if zone["program"] != "manual":
            for unit in zone["units"]:
                _own_rhythm(app, unit["serial"])


# ---- native zones of the manufacturer ----


def _house_id(app: App) -> int:
    """Number of the house, needed to set up a unit. The units themselves broadcast it."""
    if known := app.zone_settings["house_id"]:
        return known
    seen = [air.data.house_id for air in app.air.values()]
    if not seen:
        return 0
    house = max(set(seen), key=seen.count)
    data = copy.deepcopy(app.zone_config)
    data["settings"]["house_id"] = house
    set_config(app, data)
    app.log(f"House number {house} found")
    return house


def _make_standalone(app: App, device: Device) -> None:
    """Take a unit out of its native zone: master of a zone number that nobody else uses. Beeps once."""
    now = utcnow()
    # First listen for a moment, to know the house and all zones in use.
    if (now - app.started).total_seconds() < app.config["setup_delay"] or now < device.setup_next:
        return
    device.setup_next = now + timedelta(minutes=5)
    house = _house_id(app)
    if not house:
        # Nothing was sent, so the next broadcast may be used soon.
        device.setup_next = now + timedelta(seconds=10)
        app.warn_once(
            f"{device.serial}/house", f"{device.name}: cannot leave its native zone, the house number is not known yet (no broadcast received)"
        )
        return
    number = app.unit_setting(device.serial, "air_zone")
    if number == "":
        used = set(app.air) | {int(saved["air_zone"]) for saved in app.settings.values() if saved.get("air_zone") not in (None, "")}
        free = [zone for zone in range(15, -1, -1) if zone not in used]
        if not free:
            app.log(f"{device.name}: all 16 zone numbers are in use", "warning")
            return
        number = str(free[0])
        values = {"air_zone": number}
        if not app.unit_setting(device.serial, "native_role"):
            values |= {"native_role": device.status.device_role, "native_zone": app.unit_setting(device.serial, "zone")}
        change_settings(app, device.serial, values)
    send_frame(app, device, protocol.setup(device.serial, int(number), house, header=device.header))
    device.target = None
    app.log(f"{device.name}: now works on its own (zone number {number}, house {house})")


def restore_native(app: App, device: Device, role: str, zone: str) -> None:
    """Back into a zone of the manufacturer."""
    if app.is_managed(device.serial):
        raise UnitError("Remove the unit from its zone first, or set the zone to manual")
    if not zone.isdecimal() or int(zone) > 15:
        raise UnitError("The native zone is a number from 0 to 15")
    house = _house_id(app)
    if not house:
        raise UnitError("The house number is not known yet")
    send_frame(app, device, protocol.setup(device.serial, int(zone), house, role, device.header))
    change_settings(app, device.serial, {"air_zone": "", "native_role": "", "native_zone": ""})
    app.log(f"{device.name}: back in native zone {zone} as {role}")


# ---- Home Assistant ----


def zone_payload(app: App, zone: dict) -> dict[str, Any]:
    run = app.runs.get(zone["id"])
    return {
        "program": zone["program"],
        "reason": run.reason if run else "starting",
        "light": run.light if run else "day",
        "quiet": "ON" if run and run.quiet else "OFF",
        "status_text": app.status_text(zone),
    }


def publish_zone(app: App, zone: dict, *, announce: bool = False) -> None:
    if not app.mqtt_online:
        return
    if announce:
        for topic, payload in zone_entities(app, zone).items():
            app.publish(topic, payload, absolute=True)
    payload = zone_payload(app, zone)
    shown = json.dumps(payload)
    run = app.runs.get(zone["id"])
    if run:
        if not announce and run.shown == shown:
            return
        run.shown = shown
    app.publish(f"zone_{zone['id']}/state", payload)
