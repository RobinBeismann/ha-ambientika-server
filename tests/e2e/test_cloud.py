"""Names and zones from a stand-in for the cloud of the manufacturer."""

import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest
from conftest import App, free_port, wait_for
from fan_simulator import FanSimulator

HOUSES = [{"name": "Haus", "rooms": [{"devices": [
    {"name": "Bad 2", "serialNumber": "441BF6000001", "role": "Master", "zoneIndex": 3},
    {"name": "Büro", "serialNumber": "441BF6000002", "role": "SlaveOppositeMaster", "zoneIndex": 3},
]}]}]


@pytest.fixture
def cloud():
    calls = []

    class Handler(BaseHTTPRequestHandler):
        def answer(self, code, data):
            body = json.dumps(data).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.append(("POST", self.path))
            ok = data == {"username": "me@example.org", "password": "right"}
            self.answer(200 if ok else 401, {"jwtToken": "abc"} if ok else {"message": "no"})

        def do_GET(self):
            calls.append(("GET", self.path))
            ok = self.headers["Authorization"] == "Bearer abc"
            self.answer(200 if ok else 401, HOUSES if ok else {})

        def log_message(self, *_):
            pass

    server = HTTPServer(("127.0.0.1", free_port()), Handler)
    server.calls = calls
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server
    server.shutdown()


def start(tmp_path, broker, cloud, password):
    app = App(tmp_path, broker, base_topic="cloudtest", cloud_username="me@example.org", cloud_password=password,
              cloud_url=f"http://127.0.0.1:{cloud.server_port}")
    app.start()
    return app


def test_names_and_groups_are_loaded(tmp_path, broker, cloud):
    app = start(tmp_path, broker, cloud, "right")
    units = [FanSimulator(app.unit_port, "441BF6000001").connect(), FanSimulator(app.unit_port, "441BF6000002", role=2).connect()]
    try:
        wait_for(lambda: app.unit("441BF6000001")["name"] == "Bad 2" and app.unit("441BF6000002")["name"] == "Büro")
        assert app.unit("441BF6000002")["follows"] == "441BF6000001"
        assert cloud.calls == [("POST", "/Users/authenticate"), ("GET", "/House/houses-info")]
        assert "right" not in app.log.read_text()
    finally:
        for unit in units:
            unit.disconnect()
        app.stop()


def test_wrong_password_is_tried_only_once(tmp_path, broker, cloud):
    app = start(tmp_path, broker, cloud, "wrong")
    try:
        wait_for(lambda: "login refused (401)" in app.log.read_text())
        assert cloud.calls == [("POST", "/Users/authenticate")]
    finally:
        app.stop()
