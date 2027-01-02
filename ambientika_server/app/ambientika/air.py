"""Broadcasts of the units: one UDP port per possible zone.

A master repeats its own broadcast every 27 s and sends every change at once.
"""

from __future__ import annotations

import asyncio
import socket

from .core import Air, App, utcnow
from .protocol import parse_broadcast
from .units import publish_state


class _Listener(asyncio.DatagramProtocol):
    def __init__(self, app: App) -> None:
        self.app = app

    def datagram_received(self, data: bytes, addr: tuple) -> None:
        receive(self.app, data, addr)


def receive(app: App, data: bytes, address: tuple) -> None:
    broadcast = parse_broadcast(data)
    text = f" zone {broadcast.zone} {broadcast.direction} {broadcast.stage}" if broadcast else ""
    app.log(f"<~ {address[0]}:{address[1]} {data.hex()}{text}", "debug")
    if broadcast is None:
        return
    now = utcnow()
    old = app.air.get(broadcast.zone)
    turned = old is None or old.data.direction != broadcast.direction
    app.air[broadcast.zone] = Air(broadcast, address[0], now, now if turned else old.since)
    app.air_status = "receiving"
    if turned:
        for device in app.devices.values():
            if app.unit_setting(device.serial, "air_zone") == str(broadcast.zone):
                publish_state(app, device)


async def open_sockets(app: App) -> list[asyncio.DatagramTransport]:
    first = app.config["air_port"]
    transports: list[asyncio.DatagramTransport] = []
    if not first:
        return transports
    loop = asyncio.get_running_loop()
    try:
        for zone in range(16):
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.setblocking(False)
                sock.bind(("0.0.0.0", first + zone))
                transport, _ = await loop.create_datagram_endpoint(lambda: _Listener(app), sock=sock)
            except OSError:
                sock.close()
                raise
            transports.append(transport)
        app.air_status = "waiting for the first broadcast"
    except OSError as error:
        app.air_status = f"not available: {error}"
        app.log(f"Broadcasts of the units: {app.air_status}", "warning")
    return transports
