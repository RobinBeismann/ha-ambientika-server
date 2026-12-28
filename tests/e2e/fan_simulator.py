"""Simulated Ambientika Smart unit.

Behaves as documented by sragas/ambientika-local-control,
alexlenk/ambientika-local-control-ha-addon and ambientika-eu/ambientika-local-app:
it opens one permanent TCP connection, sends its firmware and then its status,
repeats the status, and answers every mode command with a new status.

Whether a real unit beeps cannot be simulated; the tests only check the bytes.
"""

from __future__ import annotations

import socket
import threading
import time


class FanSimulator:
    """One unit. generation: "1.1.14" (22 bytes), "0.0.28" (21) or "0.0.11" (19)."""

    def __init__(self, port, serial="001122334455", generation="1.1.14", role=0, interval=30.0, air_port=0, zone=0, house=33272):
        self.port, self.serial, self.generation = port, serial.upper(), generation
        self.mac = bytes.fromhex(serial)
        self.header = 0x20 if generation == "1.1.14" else 0x00
        # mode, speed, humidity level, °C, %, air, alarm, filter, night, role, last mode, light, dBm
        self.values = [2, 0, 1, 22, 48, 1, 0, 0, 0, role, 1, 2, 0xD0]
        self.schedule = 1
        self.interval = interval
        self.commands: list[bytes] = []
        self.sock: socket.socket | None = None
        self.air_port, self.zone, self.house = air_port, zone, house
        self.setups: list[bytes] = []

    @property
    def mode(self):
        return self.values[0]

    def firmware_frame(self):
        parts = bytes(int(p) for p in self.generation.split("."))
        at = b"\x02\x04\x02\x00" if self.header else b"\x02\x01\x00\x00"
        return bytes([3, self.header]) + self.mac + parts + parts + at

    def status_frame(self):
        frame = bytes([1, self.header]) + self.mac + bytes(self.values) + bytes([self.schedule])
        return frame[: {"1.1.14": 22, "0.0.28": 21, "0.0.11": 19}[self.generation]]

    def connect(self):
        self.sock = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        self.sock.settimeout(0.2)
        self.sock.sendall(self.firmware_frame())
        time.sleep(0.1)
        self.send_status()
        threading.Thread(target=self._run, args=(self.sock,), daemon=True).start()
        return self

    def send_status(self):
        if sock := self.sock:
            sock.sendall(self.status_frame())
            self.send_air()

    def send_air(self):
        """Broadcast of a master: what the fan does (only the directions the app itself selects)."""
        if not self.air_port or self.values[9] != 0:
            return
        direction = {7: 1, 8: 2}.get(self.mode, 0)
        coupling = 3 if direction else 2
        frame = bytes([0x65, 0x30 | self.zone, coupling << 4 | direction << 2 | self.values[1] & 3]) + self.house.to_bytes(4, "big")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            udp.sendto(frame, ("127.0.0.1", self.air_port + self.zone))

    def disconnect(self):
        sock, self.sock = self.sock, None
        if sock:
            sock.close()

    def _run(self, sock):
        due = time.monotonic() + self.interval
        while self.sock is sock:
            try:
                data = sock.recv(256)
                if not data:
                    return
                # TCP keeps no borders: several commands can arrive at once.
                start = bytes([2, self.header]) + self.mac
                assert data.startswith(start), data.hex()
                for part in data.split(start)[1:]:
                    self._handle(start + part)
            except TimeoutError:
                pass
            except OSError:
                return
            if time.monotonic() > due:
                due = time.monotonic() + self.interval
                try:
                    self.send_status()
                except OSError:
                    return

    def _handle(self, data):
        assert data[0] == 2 and data[1] == self.header and data[2:8] == self.mac, data.hex()
        if data[8] == 0:
            # Role, zone and house; the status shows only the role.
            assert len(data) == 15
            self.setups.append(data)
            self.values[9], self.zone, self.house = data[9], data[10], int.from_bytes(data[11:15], "little")
            self.send_status()
            return
        self.commands.append(data)
        if data[8] == 1:
            assert len(data) in (13, 14)
            if data[9] != self.values[0]:
                self.values[10] = self.values[0]
            self.values[0:3] = data[9:12]
            self.values[11] = data[12]
            if len(data) == 14:
                self.schedule = data[13]
        elif data[8] == 3:
            assert len(data) == 9
            self.values[7] = 0
        time.sleep(0.1)
        self.send_status()
