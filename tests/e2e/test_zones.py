"""Own zones: simulated units, sensors and switches from a real Home Assistant."""

import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest
import requests
from conftest import App, wait_for
from fan_simulator import FanSimulator

BATH, OFFICE = "AA0000000001", "AA0000000002"
OFF, INTAKE, EXTRACTION = 11, 8, 7


@pytest.fixture(scope="module")
def supervisor(ha):
    """The Supervisor passes /core/api/* on to Home Assistant."""

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.forward("POST", self.rfile.read(int(self.headers["Content-Length"])))

        def do_GET(self):
            self.forward("GET", None)

        def forward(self, method, body):
            assert self.path.startswith("/core/api/"), self.path
            headers = ha.headers | {"Content-Type": "application/json"}
            answer = requests.request(method, ha.url + self.path.removeprefix("/core"), data=body, headers=headers, timeout=10)
            self.send_response(answer.status_code)
            self.send_header("Content-Type", answer.headers["Content-Type"])
            self.send_header("Content-Length", str(len(answer.content)))
            self.end_headers()
            self.wfile.write(answer.content)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{server.server_port}"
    server.shutdown()


@pytest.fixture(scope="module")
def zone_app(tmp_path_factory, broker, supervisor):
    a = App(tmp_path_factory.mktemp("zones"), broker, supervisor_url=supervisor, supervisor_token="t", base_topic="zones")
    a.start()
    yield a
    a.stop()


@pytest.fixture
def pair(zone_app):
    """Bathroom as master and office as its slave, as the manufacturer sets them up."""
    bath = FanSimulator(zone_app.unit_port, BATH, air_port=zone_app.air_port, zone=3).connect()
    office = FanSimulator(zone_app.unit_port, OFFICE, "0.0.28", role=2, air_port=zone_app.air_port, zone=3).connect()
    wait_for(lambda: zone_app.unit(BATH)["online"] and zone_app.unit(OFFICE)["online"])
    yield bath, office
    zone_app.zones()
    bath.disconnect()
    office.disconnect()


def sensor(ha, name, value, **attributes):
    assert requests.post(f"{ha.url}/api/states/{name}", json={"state": str(value), "attributes": attributes}, headers=ha.headers, timeout=10).ok


def test_whole_zone(zone_app, pair, ha):
    bath, office = pair
    sensor(ha, "sensor.bath", 50, unit_of_measurement="%")
    sensor(ha, "sensor.office", 50)
    sensor(ha, "sensor.lux", 1000)
    for name in ("light.ceiling", "light.floor", "binary_sensor.bed"):
        sensor(ha, name, "off")
    unit = {"speeds": {"day": "medium", "twilight": "low", "dark": "off", "quiet": "low"}}
    zone = {
        "id": "bath", "name": "Bad + Büro", "quiet_entities": ["light.ceiling", "light.floor", "binary_sensor.bed"], "boost": False,
        "units": [unit | {"serial": BATH, "humidity_entities": "sensor.bath"}, unit | {"serial": OFFICE, "humidity_entities": "sensor.office"}],
    }
    settings = {"light_entity": "sensor.lux", "twilight_below": 50, "dark_below": 5, "half_cycle": 50}
    zone_app.zones(zone, **settings)

    # Both become independent, each with its own zone number, in the house that the master has announced.
    wait_for(lambda: bath.setups and office.setups, 15, "setup")
    assert {bath.values[9], office.values[9]} == {0}
    assert bath.zone != office.zone and 3 not in (bath.zone, office.zone)
    assert bath.house == office.house == 33272
    wait_for(lambda: {bath.mode, office.mode} == {INTAKE, EXTRACTION} and bath.values[1] == office.values[1] == 1, 20, "opposite directions")

    # Humid bathroom: air goes out there. Humid office: the other way round.
    sensor(ha, "sensor.bath", 80)
    wait_for(lambda: zone_app.state()["control"]["zones"][0]["state"]["reason"] == "humidity", 25)
    wait_for(lambda: (bath.mode, office.mode) == (EXTRACTION, INTAKE), 15, "out of the bathroom")
    zone_app.zones()
    sensor(ha, "sensor.bath", 50)
    sensor(ha, "sensor.office", 80)
    zone_app.zones(zone, **settings)
    wait_for(lambda: (bath.mode, office.mode) == (INTAKE, EXTRACTION), 25, "out of the office")
    wait_for(lambda: zone_app.unit(OFFICE)["state"]["airflow"] == "extraction", 10, "broadcast")
    wait_for(lambda: zone_app.state()["control"]["zones"][0]["state"]["reason"] == "humidity", 25)

    # One light of several is enough; the mode stays while another one is still on.
    sensor(ha, "light.floor", "on")
    wait_for(lambda: bath.values[1] == office.values[1] == 0, 25, "presence")
    sensor(ha, "binary_sensor.bed", "on")
    sensor(ha, "light.floor", "off")
    time.sleep(12)
    assert bath.values[1] == office.values[1] == 0

    # Nobody else may control the units now, and nothing was sent with a foreign mode or a beep.
    assert zone_app.post(BATH, "command", {"operating_mode": "smart"}).status_code == 400
    assert {c[9] for c in bath.commands} <= {OFF, INTAKE, EXTRACTION, 2}
    assert {c[13] for c in bath.commands} == {2}
    assert len(bath.setups) == len(office.setups) == 1

    # Home Assistant shows and controls the zone.
    wait_for(lambda: [s["state"] for s in ha.states().values() if s["state"].startswith("Entfeuchtet, Abluft: ") and s["state"].endswith("jetzt: Anwesenheit")][2:], 20, "status text of both units and the zone")
    program = wait_for(lambda: next(e for e, s in ha.states().items() if e.startswith("select.") and "bad" in e and s["state"] == "auto"), 20)
    ha.call("select.select_option", program, option="off")
    wait_for(lambda: bath.mode == office.mode == OFF, 15, "switched off")

    # And back to the native zone.
    zone_app.zones()
    assert zone_app.post(OFFICE, "native", {"role": "slave_opposite_master", "zone": 3}).ok
    wait_for(lambda: (office.values[9], office.zone, office.house) == (2, 3, 33272))


def test_outdoor_sources(zone_app, pair, ha):
    def outdoor(own="", general=""):
        zone_app.zones({"name": "A", "units": [{"serial": BATH, "outdoor_temperature_entity": own}]}, outdoor_temperature_entity=general)
        return lambda: zone_app.state()["control"]["zones"][0]["rooms"][0]["outdoor"]

    sensor(ha, "weather.test", "rainy", temperature=9.5, humidity=90)
    sensor(ha, "sensor.north", 7)
    sensor(ha, "sensor.garden", 8)
    for own, general, value, source in (("sensor.north", "sensor.garden", 7, "own"), ("", "sensor.garden", 8, "general"), ("", "", 9.5, "weather")):
        read = outdoor(own, general)
        wait_for(lambda r=read, v=value, s=source: (o := r())["temperature"] == v and o["temperature_source"] == s and o["humidity"] == 90, 25, source)


def test_forecast(zone_app, pair, ha):
    control = lambda: zone_app.state()["control"]
    reason = lambda: control()["zones"][0]["state"]["reason"]
    sensor(ha, "sensor.garden", 18)
    sensor(ha, "sensor.garden_humidity", 60)
    sensor(ha, "sensor.bath", 61)
    sensor(ha, "sensor.office", 50)
    zone = {"name": "A", "units": [{"serial": BATH, "humidity_entities": "sensor.bath"}, {"serial": OFFICE, "humidity_entities": "sensor.office"}]}
    settings = {"outdoor_temperature_entity": "sensor.garden", "outdoor_humidity_entity": "sensor.garden_humidity", "weather_entity": "weather.zz_forecast"}
    zone_app.zones(zone, **settings)
    wait_for(lambda: reason() == "pendulum", 25)
    assert control()["forecast"] is None
    zone_app.zones(zone, forecast=True, **settings)
    wait_for(lambda: reason() == "predrying", 45, "drying early")
    assert control()["forecast"]["temperature"] == 27 and not control()["forecast"]["error"]
    # The office may still wait for its setup, which is sent at most every 5 minutes.
    wait_for(lambda: pair[0].mode == EXTRACTION, 20, "out of the bathroom")
    sensor(ha, "sensor.bath", 50)
    wait_for(lambda: reason() == "precooling", 25, "cooling early")
    zone_app.zones(zone, forecast=True, **settings | {"weather_entity": "weather.missing"})
    wait_for(lambda: control()["forecast"]["error"], 30, "error is shown")
    zone_app.zones()


def test_humidity_sensor_is_no_temperature(zone_app, pair, ha):
    sensor(ha, "sensor.mixed_up", 49, unit_of_measurement="%")
    zone_app.zones({"name": "A", "units": [{"serial": BATH, "temperature_entity": "sensor.mixed_up", "humidity_entities": "sensor.mixed_up"}]})
    room = lambda: zone_app.state()["control"]["zones"][0]["rooms"][0]
    wait_for(lambda: room()["humidity"] == 49 and room()["temperature"] == 22, 25, "temperature of the unit")


def test_missing_unit_is_thrown_out_of_the_wifi(zone_app, pair, ha):
    """A real script in a real Home Assistant gets the MAC of the unit; the template for UniFi is valid there."""
    bath, office = pair
    zone = {"name": "A", "units": [{"serial": BATH}, {"serial": OFFICE}]}
    kick = lambda: requests.post(f"{zone_app.url}/api/reconnect/{OFFICE}", json={}, timeout=30)
    zone_app.zones(zone, reconnect_action="auto")
    # The UniFi action of Home Assistant takes any device that has the MAC as connection.
    template = "{% for e in integration_entities('mqtt') %}{{ device_attr(device_id(e), 'connections') }}{% endfor %}"
    find = lambda: requests.post(f"{ha.url}/api/template", json={"template": template}, headers=ha.headers, timeout=10).text.lower()
    wait_for(lambda: "'mac', 'aa:00:00:00:00:02'" in find(), 20, "MAC in the device registry")
    office.disconnect()
    wait_for(lambda: [x["serial"] for x in zone_app.state()["control"]["lost"]] == [OFFICE], 130, "missing unit")
    answer = kick()
    assert answer.status_code == 400 and "UniFi" in answer.json()["error"]
    zone_app.zones(zone, reconnect_action="script.kick_unit")
    assert kick().ok
    wait_for(lambda: ha.states()["input_text.kicked"]["state"] == "aa:00:00:00:00:02", 10, "script called")
    office.connect()
    wait_for(lambda: zone_app.state()["control"]["lost"] == [], 15, "back again")


def test_wrong_zone_is_explained(zone_app):
    answer = requests.post(f"{zone_app.url}/api/zones", json={"zones": [{"name": ""}]}, timeout=5)
    assert answer.status_code == 400 and "name" in answer.json()["error"]
    assert requests.post(f"{zone_app.url}/api/zones", data="zones=1", timeout=5).status_code == 415


def test_entity_list_for_the_web_page(zone_app, ha):
    sensor(ha, "sensor.bath", 50, device_class="humidity", friendly_name="Bad Feuchte")
    sensor(ha, "light.ceiling", "off", friendly_name="Deckenlicht")
    entities = requests.get(f"{zone_app.url}/api/entities", timeout=20).json()
    assert ["sensor.bath", "Bad Feuchte", "humidity"] in entities
    assert ["light.ceiling", "Deckenlicht", ""] in entities


def test_units_reverse_on_their_own_when_the_app_stops(tmp_path, broker):
    app = App(tmp_path, broker, base_topic="stopping")
    app.start()
    fan = FanSimulator(app.unit_port, BATH, air_port=app.air_port, zone=3).connect()
    try:
        wait_for(lambda: app.unit(BATH)["online"])
        app.zones({"name": "A", "units": [{"serial": BATH}]})
        wait_for(lambda: fan.mode in (INTAKE, EXTRACTION), 60)
    finally:
        app.stop()
    wait_for(lambda: fan.mode == 2, 5, "heat recovery")
