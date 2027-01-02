"""Web page and API (Home Assistant ingress)."""

from __future__ import annotations

from datetime import timedelta
from pathlib import Path
from typing import Any

from aiohttp import web

from . import VERSION, protocol, reconnect, sensors, zones
from .core import App, Device, clean_serial, iso, utcnow
from .http import RequestError
from .units import MODE_SETTINGS, UnitError, add_command, change_settings, reset_filter, send_frame, send_test, state_payload

PAGE = Path(__file__).parent.parent / "web" / "index.html"
REFUSED = (UnitError, RequestError, ValueError, OSError)


def overview(app: App) -> dict[str, Any]:
    """Everything the web page shows."""
    return {
        "version": VERSION,
        "language": app.language,
        "mqtt": app.mqtt_status,
        "dns": app.dns_status,
        "control": _control(app),
        "air": {"status": app.air_status, "zones": [
            {"zone": air.data.zone, "coupling": air.data.coupling, "direction": air.data.direction, "stage": air.data.stage,
             "house_id": air.data.house_id, "address": air.address, "time": iso(air.time), "since": iso(air.since)}
            for air in app.air.values()
        ]},
        "raw_commands": bool(app.config["enable_raw_commands"]),
        "flags": list(protocol.COMMAND_FLAGS),
        "modes": list(protocol.MODES),
        "mode_settings": {mode: list(settings) for mode, settings in MODE_SETTINGS.items()},
        "log": list(app.lines),
        "devices": [_device(app, device) for device in sorted(app.devices.values(), key=lambda device: device.name.casefold())],
    }


def _device(app: App, device: Device) -> dict[str, Any]:
    serial = device.serial
    return {
        "serial": serial, "name": device.name, "online": device.online, "master": device.is_master, "light_sensor": device.light_sensor,
        "follows": "" if device.is_master else clean_serial(app.unit_setting(serial, "master")),
        "active_flag": app.command_flag(device),
        "native": {key: app.unit_setting(serial, name) for key, name in (("role", "native_role"), ("zone", "native_zone"), ("own", "air_zone"))},
        "managed": app.is_managed(serial),
        "last_seen": iso(device.last_seen),
        "state": state_payload(app, device) if device.status else None,
    }


def _control(app: App) -> dict[str, Any]:
    forecast = None
    if app.forecast:
        forecast = {
            "entity": app.forecast.entity, "error": app.forecast.error,
            "temperature": app.outlook.temperature if app.outlook else None,
            "absolute": max(app.outlook.absolute) if app.outlook else None,
        }
    zone_list = []
    for zone in app.zones:
        run = app.runs.get(zone["id"])
        zone_list.append(zone | {
            "state": zones.zone_payload(app, zone), "period": run.period if run else "day", "rooms": run.rooms if run else [],
        })
    return {
        "settings": app.zone_settings,
        "outdoor": app.outdoor,
        "error": app.values_error,
        "forecast": forecast,
        "lost": [
            {"serial": unit.serial, "name": app.unit_name(unit.serial), "since": iso(unit.since), "alive": unit.alive,
             "tries": unit.entry.tries, "last": iso(unit.entry.last), "result": unit.entry.result}
            for unit in reconnect.missing_units(app)
        ],
        "zones": zone_list,
    }


def is_healthy(app: App) -> bool:
    return utcnow() - app.heartbeat < timedelta(seconds=60)


@web.middleware
async def _answer_errors(request: web.Request, handler: Any) -> web.StreamResponse:
    """Mistakes as JSON. Only JSON is accepted, so that no foreign web page can submit a form here."""
    if request.method == "POST" and request.content_type != "application/json":
        return web.json_response({"error": "JSON expected"}, status=415)
    try:
        return await handler(request)
    except REFUSED as error:
        return web.json_response({"error": str(error)}, status=400)


async def _body(request: web.Request) -> dict[str, Any]:
    data = await request.json() if request.can_read_body else {}
    if not isinstance(data, dict):
        raise ValueError("JSON object expected")
    return data


def create(app: App) -> web.Application:
    routes = web.RouteTableDef()
    done = {"ok": True}

    @routes.get("/")
    async def page(_: web.Request) -> web.Response:
        return web.Response(text=PAGE.read_text("utf-8"), content_type="text/html")

    @routes.get("/health")
    async def health(_: web.Request) -> web.Response:
        healthy = is_healthy(app)
        return web.json_response({"healthy": healthy}, status=200 if healthy else 503)

    @routes.get("/api/state")
    async def state(_: web.Request) -> web.Response:
        return web.json_response(overview(app))

    @routes.get("/api/entities")
    async def entities(_: web.Request) -> web.Response:
        try:
            return web.json_response(await sensors.list_entities(app))
        except RequestError:
            return web.json_response([])

    @routes.post("/api/zones")
    async def save_zones(request: web.Request) -> web.Response:
        """Settings and all zones at once; the answer contains the first mistake as text."""
        zones.set_config(app, await _body(request))
        return web.json_response(done)

    @routes.post("/api/reconnect/{serial}")
    async def reconnect_unit(request: web.Request) -> web.Response:
        await reconnect.reconnect_now(app, request.match_info["serial"].upper())
        return web.json_response(done)

    @routes.post("/api/devices/{serial}/{action}")
    async def device_action(request: web.Request) -> web.Response:
        device = app.devices.get(request.match_info["serial"].upper())
        if device is None:
            return web.json_response({"error": "unknown unit"}, status=404)
        data = {key: "" if value is None else str(value) for key, value in (await _body(request)).items()}
        match request.match_info["action"]:
            case "command":
                add_command(app, device, data)
            case "test":
                send_test(app, device, data.get("flag", ""), data.get("operating_mode", ""))
            case "settings":
                change_settings(app, device.serial, data)
            case "filter-reset":
                reset_filter(app, device)
            case "native":
                zones.restore_native(app, device, data.get("role", ""), data.get("zone", ""))
            case "raw":
                if not app.config["enable_raw_commands"]:
                    raise UnitError("raw commands are switched off (option enable_raw_commands)")
                send_frame(app, device, protocol.parse_hex(data.get("hex", "")))
            case _:
                raise UnitError("unknown action")
        return web.json_response(done)

    server = web.Application(middlewares=[_answer_errors])
    server.add_routes(routes)
    return server
