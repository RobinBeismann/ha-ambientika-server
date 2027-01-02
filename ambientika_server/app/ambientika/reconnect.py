"""Units that should be here but are not.

After an outage they can stay with a dead connection or with the cloud of the manufacturer. The app
cannot reach them, because units only ever connect by themselves. So the Wi-Fi controller throws them out.
"""

from __future__ import annotations

import contextlib
from dataclasses import dataclass
from datetime import datetime, timedelta

from .core import App, Lost, utcnow
from .http import RequestError, home_assistant, template


@dataclass
class Missing:
    serial: str
    since: datetime
    alive: bool  # still sends broadcasts: it has power and Wi-Fi, but talks to somebody else
    entry: Lost


def missing_units(app: App) -> list[Missing]:
    result = []
    for serial in dict.fromkeys([unit["serial"] for zone in app.zones for unit in zone["units"]] + list(app.devices)):
        device = app.devices.get(serial)
        if device and device.online:
            app.lost.pop(serial, None)
            continue
        since = max(device.last_seen, app.started) if device else app.started
        result.append(Missing(serial, since, app.unit_air(serial) is not None, app.lost.setdefault(serial, Lost())))
    return result


async def reconnect_next(app: App, now: datetime | None = None) -> None:
    """One attempt per call, so that not all units leave the Wi-Fi at once. Pauses grow up to an hour."""
    now = now or utcnow()
    settings = app.zone_settings
    if settings["reconnect_action"] in ("", "off") or not app.config["supervisor_token"]:
        return
    # Without the own DNS server a unit would only find the cloud again.
    if app.config["dns_enabled"] and "->" not in app.dns_status:
        return
    wait = timedelta(minutes=settings["reconnect_after"])
    due = [unit for unit in missing_units(app) if now - unit.since >= wait and (unit.entry.next is None or now >= unit.entry.next)]
    if due:
        unit = min(due, key=lambda unit: unit.entry.tries)
        with contextlib.suppress(RequestError):  # already in the log
            await _try(app, unit, now, by_hand=False)


async def reconnect_now(app: App, serial: str) -> None:
    """Attempt at the request of the user."""
    for unit in missing_units(app):
        if unit.serial == serial:
            await _try(app, unit, utcnow(), by_hand=True)


async def _try(app: App, unit: Missing, now: datetime, *, by_hand: bool) -> None:
    entry = unit.entry
    entry.tries += 1
    entry.last = now
    entry.next = now + timedelta(minutes=min(60, app.zone_settings["reconnect_after"] * 2 ** min(entry.tries - 1, 10)))
    name = app.unit_name(unit.serial)
    try:
        way = await _throw_out(app, unit.serial)
    except RequestError as error:
        entry.result = str(error)
        app.log(f"{name} is missing and could not be reconnected: {error}", "warning" if entry.tries <= 3 else "debug")
        raise
    entry.result = "ok"
    alive = " (it has Wi-Fi, but is not connected here)" if unit.alive else ""
    app.log(
        f"{name} is missing{alive}: disconnected from the Wi-Fi by {way}, attempt {entry.tries}",
        "info" if entry.tries <= 3 or by_hand else "debug",
    )


async def _throw_out(app: App, serial: str) -> str:
    """Let the Wi-Fi controller throw out one unit, so that it asks for the address of the server again."""
    action = app.zone_settings["reconnect_action"]
    mac = ":".join(serial[i : i + 2] for i in range(0, 12, 2))
    if action.startswith("script."):
        await home_assistant(
            app, f"services/script/{action.removeprefix('script.')}", {"mac": mac.lower(), "serial": serial, "name": app.unit_name(serial)}
        )
        return action
    if action != "auto":
        raise RequestError("reconnecting is switched off")
    domains = {entry["domain"] for entry in await home_assistant(app, "services")}
    if "unifi" in domains:
        # The action wants a device of Home Assistant and only reads its MAC. The own device of the
        # unit has one, so it does not matter whether UniFi creates devices for its clients.
        found = await template(
            app,
            "{% set ns = namespace(id='') %}{% for i in ['unifi', 'mqtt'] %}{% for e in integration_entities(i) if not ns.id %}"
            "{% set d = device_id(e) %}"
            f"{{% for c in (device_attr(d, 'connections') or []) if d %}}{{% if c[1] | lower == '{mac.lower()}' %}}"
            "{% set ns.id = d %}{% endif %}{% endfor %}{% endfor %}{% endfor %}{{ {'id': ns.id} | to_json }}",
        )
        if not isinstance(found, dict) or not found.get("id"):
            raise RequestError("Home Assistant has no device with the MAC of this unit yet")
        await home_assistant(app, "services/unifi/reconnect_client", {"device_id": found["id"]})
        return "UniFi"
    if "tplink_omada" in domains:
        await home_assistant(app, "services/tplink_omada/reconnect_client", {"mac": mac.replace(":", "-")})
        return "Omada"
    raise RequestError("neither UniFi Network nor TP-Link Omada is set up in Home Assistant")
