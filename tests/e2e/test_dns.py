"""The DNS server of the app, asked by an independent DNS library."""

import socket
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import dns.flags
import dns.message
import dns.query
import dns.rcode
import dns.rrset
import pytest
from conftest import App, free_port, wait_for
from fan_simulator import FanSimulator

NAME = "app.ambientika.eu"


class Upstream:
    """Router stand-in. slow.test is answered late, never.test not at all, big.test only fits into TCP."""

    def __init__(self):
        self.port, self.names = free_port(), []
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.bind(("127.0.0.1", self.port))
        self.tcp = socket.create_server(("127.0.0.1", self.port))
        threading.Thread(target=self._udp, daemon=True).start()
        threading.Thread(target=self._tcp, daemon=True).start()

    def _answer(self, data, tcp):
        query = dns.message.from_wire(data)
        if not query.question:
            return None
        name = query.question[0].name.to_text(omit_final_dot=True)
        self.names.append(name)
        if name == "never.test":
            return None
        if name == "slow.test":
            time.sleep(1.5)
        answer = dns.message.make_response(query)
        count = 200 if name == "big.test" else 1
        if count > 1 and not tcp:
            answer.flags |= dns.flags.TC
        else:
            answer.answer.append(dns.rrset.from_text(query.question[0].name, 300, "IN", "A", *[f"10.9.{i // 250}.{i % 250 + 1}" for i in range(count)]))
        return answer.to_wire()

    def _udp(self):
        def reply(data, client):
            if wire := self._answer(data, False):
                self.udp.sendto(wire, client)

        while True:
            threading.Thread(target=reply, args=self.udp.recvfrom(4096), daemon=True).start()

    def _tcp(self):
        while True:
            client, _ = self.tcp.accept()
            data = client.recv(4096)
            wire = self._answer(data[2:], True)
            client.sendall(len(wire).to_bytes(2, "big") + wire)
            client.close()


@pytest.fixture(scope="module")
def upstream():
    return Upstream()


@pytest.fixture(scope="module")
def dns_app(tmp_path_factory, broker, upstream):
    app = App(tmp_path_factory.mktemp("dns"), broker, base_topic="dnstest", dns_enabled="true",
              dns_redirect_ip="127.0.0.1", dns_upstream=f"127.0.0.1:{upstream.port}")
    app.start()
    wait_for(lambda: app.state()["dns"].startswith(NAME), what="DNS server")
    yield app
    app.stop()


def ask(app, name, kind="A", tcp=False, timeout=8):
    query = dns.message.make_query(name, kind)
    function = dns.query.tcp if tcp else dns.query.udp
    return function(query, "127.0.0.1", timeout, app.dns_port)


def addresses(answer):
    return [r.address for rrset in answer.answer for r in rrset]


@pytest.mark.parametrize("tcp", [False, True])
def test_redirect(dns_app, upstream, tcp):
    assert addresses(ask(dns_app, NAME, tcp=tcp)) == ["127.0.0.1"]
    empty = ask(dns_app, NAME, "AAAA", tcp=tcp)
    assert empty.rcode() == dns.rcode.NOERROR and not empty.answer
    assert NAME not in upstream.names


@pytest.mark.parametrize("tcp", [False, True])
def test_everything_else_is_forwarded(dns_app, tcp):
    assert addresses(ask(dns_app, "example.test", tcp=tcp)) == ["10.9.0.1"]


def test_large_answer_over_tcp(dns_app):
    assert ask(dns_app, "big.test").flags & dns.flags.TC
    assert len(addresses(ask(dns_app, "big.test", tcp=True))) == 200


def test_slow_names_do_not_block_others(dns_app):
    with ThreadPoolExecutor(8) as pool:
        slow = [pool.submit(ask, dns_app, "slow.test") for _ in range(4)]
        time.sleep(0.2)
        start = time.monotonic()
        assert addresses(ask(dns_app, NAME)) and addresses(ask(dns_app, "example.test"))
        assert time.monotonic() - start < 1
        assert all(addresses(f.result()) for f in slow)


def test_silent_upstream_gives_servfail(dns_app):
    assert ask(dns_app, "never.test", timeout=10).rcode() == dns.rcode.SERVFAIL


def test_many_queries(dns_app):
    with ThreadPoolExecutor(20) as pool:
        answers = list(pool.map(lambda i: addresses(ask(dns_app, f"n{i}.test" if i % 2 else NAME)), range(300)))
    assert answers == [["10.9.0.1"] if i % 2 else ["127.0.0.1"] for i in range(300)]


def test_garbage(dns_app):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        for data in (b"", b"x", bytes(12), b"\xff" * 500):
            s.sendto(data, ("127.0.0.1", dns_app.dns_port))
    with socket.create_connection(("127.0.0.1", dns_app.dns_port)) as s:
        s.sendall(b"\x00\x01x")
    assert addresses(ask(dns_app, NAME)) == ["127.0.0.1"]


def test_unit_finds_the_server_through_dns(dns_app):
    """Complete way of a real unit: ask for the cloud, get this server, connect."""
    assert addresses(ask(dns_app, NAME)) == ["127.0.0.1"]
    unit = FanSimulator(dns_app.unit_port, "AABBCCDDEE07").connect()
    wait_for(lambda: dns_app.unit(unit.serial)["online"])
    unit.disconnect()
    assert f"{NAME} redirected for" in dns_app.log.read_text()


def test_occupied_port_does_not_stop_the_units(tmp_path, broker, upstream):
    app = App(tmp_path, broker, base_topic="dnsbusy", dns_enabled="true", dns_redirect_ip="127.0.0.1", dns_upstream=f"127.0.0.1:{upstream.port}")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind(("0.0.0.0", app.dns_port))
        app.start()
        try:
            wait_for(lambda: app.state()["dns"].startswith("not running"))
            unit = FanSimulator(app.unit_port, "AABBCCDDEE08").connect()
            wait_for(lambda: app.unit(unit.serial)["online"])
            unit.disconnect()
            s.close()
            wait_for(lambda: app.state()["dns"].startswith(NAME), 40, "DNS server starts later")
        finally:
            app.stop()


def test_off_by_default(app):
    assert app.state()["dns"] == "off"
