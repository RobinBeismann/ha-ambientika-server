"""Start a broker, the app and a real Home Assistant, and connect them."""

from __future__ import annotations

import asyncio
import os
import random
import shutil
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

import aiohttp
import pytest
import requests
from fan_simulator import FanSimulator

ROOT = Path(__file__).resolve().parents[2]
APP_IMAGE = os.environ.get("APP_IMAGE")  # test the container image instead of a local pwsh


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_for(check, timeout=30, what="condition"):
    end, last = time.monotonic() + timeout, None
    while time.monotonic() < end:
        try:
            if result := check():
                return result
        except (requests.RequestException, OSError, LookupError, TypeError, AssertionError) as err:
            last = err
        time.sleep(0.2)
    raise AssertionError(f"timeout: {what} ({last})")


def form_defaults(schema):
    """Defaults of a Home Assistant form, including its collapsed sections. TLS stays off."""
    answer = {f["name"]: f["default"] for f in schema if "default" in f}
    names = {f["name"] for f in schema}
    answer |= {k: v for k, v in {"set_client_cert": False, "set_ca_cert": "off"}.items() if k in names}
    return answer | {f["name"]: form_defaults(f["schema"]) for f in schema if f.get("type") == "expandable"}


class Broker:
    def __init__(self, path):
        self.port = free_port()
        self.config = path / "mosquitto.conf"
        self.config.write_text(f"listener {self.port} 0.0.0.0\nallow_anonymous true\n")
        self.process = None

    def start(self):
        program = shutil.which("mosquitto") or "/usr/sbin/mosquitto"
        self.process = subprocess.Popen([program, "-c", str(self.config)], stderr=self.config.with_suffix(".log").open("a"))
        wait_for(lambda: socket.create_connection(("127.0.0.1", self.port), 1).close() is None, what="broker")

    def stop(self):
        self.process.terminate()
        self.process.wait(10)


class App:
    def __init__(self, path, broker, **options):
        self.unit_port, self.web_port, self.dns_port = free_port(), free_port(), free_port()
        self.air_port = random.randrange(20000, 30000, 16)
        self.url = f"http://127.0.0.1:{self.web_port}"
        self.log = path / "app.log"
        self.process = None
        self.env = {
            "AMBIENTIKA_MQTT_HOST": "127.0.0.1", "AMBIENTIKA_MQTT_PORT": str(broker.port),
            "AMBIENTIKA_DATA_PATH": str(path), "AMBIENTIKA_LOG_LEVEL": "debug",
            "DEVICE_PORT": str(self.unit_port), "WEB_PORT": str(self.web_port), "DNS_PORT": str(self.dns_port), "AIR_PORT": str(self.air_port),
            "AMBIENTIKA_SETUP_DELAY": "0",
        } | {f"AMBIENTIKA_{k.upper()}": str(v) for k, v in options.items()}
        self.path = path

    def start(self):
        if APP_IMAGE:
            args = ["docker", "run", "--rm", "--init", "--network", "host", "-v", f"{self.path}:{self.path}"]
            for key, value in self.env.items():
                args += ["-e", f"{key}={value}"]
            args += ["--name", f"amb{self.web_port}", APP_IMAGE]
        else:
            args = ["pwsh", "-NoProfile", "-File", str(ROOT / "ambientika_server/app/server.ps1")]
        self.process = subprocess.Popen(args, env=os.environ | self.env, stdout=self.log.open("a"), stderr=subprocess.STDOUT, start_new_session=True)
        wait_for(lambda: requests.get(f"{self.url}/health", timeout=2).status_code == 200, 90, f"app start, see {self.log}")

    def stop(self):
        if APP_IMAGE:
            subprocess.run(["docker", "stop", "-t", "5", f"amb{self.web_port}"], stdout=subprocess.DEVNULL, check=False)
        else:
            # Like stopping a container: also ends dnsmasq.
            os.killpg(self.process.pid, signal.SIGTERM)
        try:
            self.process.wait(20)
        except subprocess.TimeoutExpired:
            self.process.kill()

    def state(self):
        return requests.get(f"{self.url}/api/state", timeout=5).json()

    def unit(self, serial):
        return {d["serial"]: d for d in self.state()["devices"]}[serial]

    def zones(self, *zones, **settings):
        answer = requests.post(f"{self.url}/api/zones", json={"settings": settings, "zones": list(zones)}, timeout=5)
        assert answer.ok, answer.text
        return self.state()["control"]["zones"]

    def post(self, serial, action, data=None, **kwargs):
        return requests.post(f"{self.url}/api/devices/{serial}/{action}", json=data or {}, timeout=5, **kwargs)


class HomeAssistant:
    def __init__(self, path, broker):
        self.path, self.broker = path / "ha", broker
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.path.mkdir()
        (self.path / "configuration.yaml").write_text(
            f"http:\n  server_host: 127.0.0.1\n  server_port: {self.port}\n"
            "homeassistant:\n  time_zone: Europe/Berlin\n  unit_system: metric\n"
            "api:\nconfig:\ninput_text:\n  kicked:\n"
            "script:\n  kick_unit:\n    sequence:\n      - action: input_text.set_value\n"
            "        target: {entity_id: input_text.kicked}\n        data: {value: '{{ mac }}'}\n"
            # A weather service with an hourly forecast: dry now, hot and humid from the third hour on.
            "template:\n  - weather:\n      - name: ZZ Forecast\n        condition_template: cloudy\n"
            "        temperature_template: 18\n        humidity_template: 60\n        forecast_hourly_template: >-\n"
            "          {% set ns = namespace(l=[]) %}{% for i in range(36) %}{% set ns.l = ns.l + [{'datetime': (now() + timedelta(hours=i)).isoformat(),"
            " 'condition': 'cloudy', 'temperature': 18 if i < 3 else 27, 'humidity': 60 if i < 3 else 80}] %}{% endfor %}{{ ns.l }}\n"
            "onboarding:\nlogger:\n  default: warning\n"
        )
        self.log = path / "ha.log"
        self.headers = {}
        self.process = None

    def start(self):
        self.process = subprocess.Popen(
            [sys.executable, "-m", "homeassistant", "-c", str(self.path)], stdout=self.log.open("a"), stderr=subprocess.STDOUT
        )
        wait_for(lambda: requests.get(f"{self.url}/api/onboarding", timeout=2).ok, 240, f"Home Assistant start, see {self.log}")

    def onboard(self):
        client = f"{self.url}/"
        user = {"client_id": client, "name": "Test", "username": "test", "password": "test-only", "language": "de"}
        code = requests.post(f"{self.url}/api/onboarding/users", json=user, timeout=30).json()["auth_code"]
        data = {"grant_type": "authorization_code", "code": code, "client_id": client}
        token = requests.post(f"{self.url}/auth/token", data=data, timeout=30).json()["access_token"]
        self.headers = {"Authorization": f"Bearer {token}"}
        flows = f"{self.url}/api/config/config_entries/flow"
        flow = requests.post(flows, json={"handler": "mqtt"}, headers=self.headers, timeout=240).json()
        answer = form_defaults(flow["data_schema"]) | {"broker": "127.0.0.1", "port": self.broker.port}
        result = requests.post(f"{flows}/{flow['flow_id']}", json=answer, headers=self.headers, timeout=60).json()
        assert result.get("type") == "create_entry", (flow, result)
        # Otherwise Home Assistant drops its network settings after 5 minutes and restarts.
        asyncio.run(self.command("http/config/promote"))

    async def command(self, name):
        async with aiohttp.ClientSession() as session, session.ws_connect(f"{self.url}/api/websocket") as ws:
            await ws.receive_json(timeout=10)
            await ws.send_json({"type": "auth", "access_token": self.headers["Authorization"].split()[1]})
            await ws.receive_json(timeout=10)
            await ws.send_json({"id": 1, "type": name})
            answer = await ws.receive_json(timeout=10)
            assert answer["success"], answer
            return answer["result"]

    def stop(self):
        self.process.terminate()
        try:
            self.process.wait(30)
        except subprocess.TimeoutExpired:
            self.process.kill()

    def states(self):
        answer = requests.get(f"{self.url}/api/states", headers=self.headers, timeout=10)
        return {s["entity_id"]: s for s in answer.json()}

    def state(self, entity):
        return self.states()[entity]

    def call(self, service, entity, **data):
        domain, name = service.split(".")
        answer = requests.post(
            f"{self.url}/api/services/{domain}/{name}", json={"entity_id": entity} | data, headers=self.headers, timeout=20
        )
        assert answer.ok, answer.text


@pytest.fixture(scope="session")
def workdir(tmp_path_factory):
    return tmp_path_factory.mktemp("e2e")


@pytest.fixture(scope="session")
def broker(workdir):
    b = Broker(workdir)
    b.start()
    yield b
    b.stop()


@pytest.fixture(scope="session")
def app(workdir, broker):
    names = '[{"serial":"001122334455","name":"Schlafzimmer"},{"serial":"AABBCCDDEE01","name":"Altgeraet"},{"serial":"AABBCCDDEE02","name":"Folger"}]'
    a = App(workdir, broker, devices=names)
    a.start()
    yield a
    a.stop()


@pytest.fixture(scope="session")
def ha(workdir, broker):
    h = HomeAssistant(workdir, broker)
    h.start()
    h.onboard()
    yield h
    h.stop()


@pytest.fixture
def fan(app):
    unit = FanSimulator(app.unit_port).connect()
    wait_for(lambda: app.unit(unit.serial)["online"], what="unit online")
    # Status of the previous test may still be shown until the new one is processed.
    wait_for(lambda: app.unit(unit.serial)["state"]["operating_mode"] == "heat_recovery")
    yield unit
    unit.disconnect()
