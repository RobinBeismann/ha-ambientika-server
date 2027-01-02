"""Connection to the broker of Home Assistant."""

from __future__ import annotations

import asyncio
import contextlib
import re
import uuid
from typing import Any

import aiomqtt

from . import zones
from .core import App
from .http import RequestError, request
from .units import (
    SPEEDS,
    UnitError,
    add_command,
    change_settings,
    humidity_level,
    publish_discovery,
    publish_state,
    reset_filter,
)


async def broker_settings(app: App) -> dict[str, Any]:
    """Own settings first, otherwise the broker that the Home Assistant Supervisor knows."""
    c = app.config
    if c["mqtt_host"]:
        return {"hostname": c["mqtt_host"], "port": int(c["mqtt_port"]), "username": c["mqtt_username"], "password": c["mqtt_password"]}
    if not c["supervisor_token"]:
        raise RequestError("no MQTT broker configured (option mqtt_host)")
    try:
        data = (await request("GET", f"{c['supervisor_url']}/services/mqtt", token=c["supervisor_token"], timeout=10))["data"]
        return {"hostname": data["host"], "port": int(data["port"]), "username": data.get("username"), "password": data.get("password")}
    except (RequestError, KeyError, TypeError, ValueError) as error:
        raise RequestError("Home Assistant knows no MQTT broker; install the Mosquitto app or set mqtt_host") from error


async def run(app: App, stop: asyncio.Event) -> None:
    """Stay connected until the app ends."""
    base = app.config["base_topic"]
    last_error = ""
    while not stop.is_set():
        try:
            broker = await broker_settings(app)
            async with aiomqtt.Client(
                **{key: value or None for key, value in broker.items()},
                identifier=f"ambientika-server-{uuid.uuid4().hex[:8]}",
                will=aiomqtt.Will(f"{base}/bridge/status", "offline", retain=True),
                keepalive=60,
                timeout=5,
            ) as client:
                await client.subscribe([(f"{base}/+/set/+", 0), (f"{app.config['discovery_prefix']}/status", 0)])
                app.outbox.clear()
                app.mqtt_online = True
                app.mqtt_status = f"connected to {broker['hostname']}:{broker['port']}"
                last_error = ""
                app.log(f"MQTT {app.mqtt_status}")
                publish_all(app)
                await _work(app, client, stop)
                app.mqtt_online = False
                await client.publish(f"{base}/bridge/status", "offline", retain=True)
        except Exception as error:
            # The connection is vital, so nothing may end this loop.
            expected = isinstance(error, (aiomqtt.MqttError, RequestError, OSError))
            text = str(error) if expected else f"{type(error).__name__}: {error}"
            app.mqtt_status = f"not connected: {text}"
            if text != last_error:
                app.log(f"MQTT: {text}", "warning")
                last_error = text
        finally:
            app.mqtt_online = False
        with contextlib.suppress(TimeoutError):
            await asyncio.wait_for(stop.wait(), 5)


async def _work(app: App, client: aiomqtt.Client, stop: asyncio.Event) -> None:
    """Receive and send until the app ends. A lost connection ends both with an error."""

    async def receive() -> None:
        async for message in client.messages:
            payload = message.payload if isinstance(message.payload, bytes) else str(message.payload or "").encode()
            try:
                handle(app, str(message.topic), payload.decode("utf-8", "replace"), bool(message.retain))
            except Exception as error:
                app.log(f"Message {message.topic}: {type(error).__name__}: {error}", "error")

    async def send() -> None:
        while not stop.is_set() or app.outbox:
            while app.outbox:
                message = app.outbox.popleft()
                await client.publish(message.topic, message.payload, retain=message.retain)
            await asyncio.sleep(0.05)

    receiver, sender = asyncio.create_task(receive()), asyncio.create_task(send())
    try:
        done, _ = await asyncio.wait((receiver, sender), return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        for task in (receiver, sender):
            task.cancel()
        await asyncio.gather(receiver, sender, return_exceptions=True)


def publish_all(app: App) -> None:
    app.publish("bridge/status", "online")
    for zone in app.zones:
        zones.publish_zone(app, zone, announce=True)
    # The broker still has "online" from before the start for units that have not come back.
    for serial in dict.fromkeys([*app.settings, *(unit["serial"] for zone in app.zones for unit in zone["units"])]):
        device = app.devices.get(serial)
        if device is None or device.status is None:
            app.publish(f"{serial}/availability", "offline")
    for device in app.devices.values():
        if device.status:
            publish_discovery(app, device)
            app.publish(f"{device.serial}/availability", "online" if device.online else "offline")
            publish_state(app, device)


def handle(app: App, topic: str, payload: str, retain: bool = False) -> None:
    """Handle one message from Home Assistant."""
    if topic == f"{app.config['discovery_prefix']}/status":
        if payload == "online":
            publish_all(app)
        return
    # A retained command would be executed again after every restart.
    if retain:
        return
    prefix = re.escape(app.config["base_topic"])
    if match := re.fullmatch(rf"{prefix}/zone_([a-z0-9]+)/set/program", topic):
        try:
            zones.set_program(app, match[1], payload)
        except (ValueError, OSError) as error:
            app.log(f"Zone {match[1]}: {payload} refused: {error}", "warning")
        return
    if not (match := re.fullmatch(rf"{prefix}/([0-9A-F]{{12}})/set/([a-z_]+)", topic)):
        return
    serial, field = match.groups()
    device = app.devices.get(serial)
    if device is None:
        app.log(f"Command for unknown unit {serial} ignored", "warning")
        return
    try:
        match field:
            case "power":
                add_command(app, device, {"power": payload.lower()})
            case "hvac_mode":
                add_command(app, device, {"power": "off" if payload == "off" else "on"})
            case "speed_step":
                step = round(float(payload))
                if not 0 <= step <= 3:
                    raise UnitError(f"Invalid speed {step}")
                add_command(app, device, {"fan_speed": SPEEDS[step - 1]} if step else {"power": "off"})
            case "target_humidity":
                add_command(app, device, {"humidity_level": humidity_level(float(payload))})
            case "reset_filter":
                reset_filter(app, device)
            case "command_flag":
                change_settings(app, serial, {"command_flag": payload})
            case _ if field.startswith("speed_"):
                zones.set_speed(app, serial, field.removeprefix("speed_"), payload)
            case _:
                add_command(app, device, {field: payload})
    except (UnitError, ValueError, OverflowError, OSError) as error:
        app.log(f"{device.name}: {field}={payload} refused: {error}", "warning")
        publish_state(app, device)
