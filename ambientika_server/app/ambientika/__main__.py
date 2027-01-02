"""Control server for Ambientika Smart units.

TCP 11000        units (they believe that this is app.ambientika.eu)
UDP/TCP 53       optional dnsmasq that redirects the units (option dns_enabled)
UDP 45000-45015  airflow broadcasts of the units, one port per zone
HTTP 8099        web page and API (Home Assistant ingress)
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import signal
from collections.abc import Awaitable, Callable
from datetime import timedelta
from pathlib import Path

from aiohttp import web

from . import VERSION, cloud, dns, mqtt, reconnect, sensors, zones
from .air import open_sockets
from .core import App, load_options, utcnow
from .http import RequestError, home_assistant
from .protocol import FrameReader
from .units import check_health, receive, send_pending
from .web import create

# Units send their status about every 30 s. A connection that is silent for longer is dead.
UNIT_TIMEOUT = 180


class Server:
    def __init__(self, app: App) -> None:
        self.app = app
        self.stop = asyncio.Event()
        self.connections: set[asyncio.StreamWriter] = set()
        self.dns = dns.DnsServer(app)

    async def unit_connected(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        address = writer.get_extra_info("peername")[0]
        frames = FrameReader()
        self.connections.add(writer)
        try:
            while data := await asyncio.wait_for(reader.read(4096), UNIT_TIMEOUT):
                try:
                    receive(self.app, frames, data, writer, address)
                except Exception as error:
                    self.app.log(f"Unit data: {type(error).__name__}: {error}", "error")
        except (OSError, TimeoutError):
            pass
        finally:
            self.connections.discard(writer)
            writer.close()

    async def every(self, seconds: float, work: Callable[[], Awaitable[None] | None], name: str) -> None:
        """Repeat something until the app ends. One failure must not stop it."""
        while not self.stop.is_set():
            try:
                result = work()
                if result is not None:
                    await result
            except Exception as error:
                self.app.log(f"{name}: {type(error).__name__}: {error}", "error")
            await asyncio.sleep(seconds)

    def beat(self) -> None:
        self.app.heartbeat = utcnow()
        send_pending(self.app)

    async def read_weather(self) -> None:
        """Outdoor weather of the options, for the regular requests of the units."""
        app, c = self.app, self.app.config
        names = c["weather_temperature_entity"], c["weather_humidity_entity"]
        if not (all(names) and c["supervisor_token"]):
            return
        try:
            values = [float((await home_assistant(app, f"states/{name}", timeout=5))["state"]) for name in names]
            app.weather = values[0], values[1], utcnow()
        except (RequestError, KeyError, TypeError, ValueError) as error:
            app.log(f"Outdoor weather not available: {error}", "warning")

    async def run(self) -> None:
        app = self.app
        loop = asyncio.get_running_loop()
        for name in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(name, self.stop.set)
        app.log(f"Ambientika Server {VERSION}")
        app.load_settings()
        units = await asyncio.start_server(self.unit_connected, "0.0.0.0", app.config["device_port"])
        runner = web.AppRunner(create(app), access_log=None)
        await runner.setup()
        await web.TCPSite(runner, "0.0.0.0", app.config["web_port"]).start()
        sockets = await open_sockets(app)
        broker = asyncio.create_task(mqtt.run(app, self.stop))
        tasks = [
            asyncio.create_task(self.every(seconds, work, name))
            for seconds, work, name in (
                (0.05, self.beat, "Commands"),
                (0.5, lambda: zones.update(app), "Zones"),
                (5, lambda: check_health(app), "Health"),
                (5, self.dns.check, "DNS server"),
                (1, lambda: sensors.read_values(app), "Sensors"),
                (1, lambda: sensors.read_forecast(app), "Forecast"),
                (15, lambda: reconnect.reconnect_next(app), "Missing units"),
                (60, lambda: cloud.update(app), "Cloud"),
                (timedelta(minutes=10).total_seconds(), self.read_weather, "Weather"),
            )
        ]
        await self.stop.wait()

        # The container ends: first hand the units over to their own heat recovery.
        for task in tasks:
            task.cancel()
        zones.hand_over(app)
        units.close()
        for writer in list(self.connections):
            with contextlib.suppress(OSError, TimeoutError):
                await asyncio.wait_for(writer.drain(), 1)
        try:
            await asyncio.wait_for(broker, 4)
        except TimeoutError:
            app.log("MQTT did not end in time", "warning")
        for socket in sockets:
            socket.close()
        for writer in list(self.connections):
            writer.close()
        self.dns.stop()
        await runner.cleanup()


def main() -> None:
    path = "/data/options.json"
    try:
        options = load_options(path)
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit(f"{Path(path)} could not be read: {error}") from error
    asyncio.run(Server(App(options)).run())


if __name__ == "__main__":
    main()
