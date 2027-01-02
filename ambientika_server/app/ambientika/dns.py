"""Optional DNS server: dnsmasq redirects the one name that the units ask for."""

from __future__ import annotations

import subprocess
from datetime import timedelta
from typing import Any

from .core import LONG_AGO, App, utcnow


def arguments(config: dict[str, Any]) -> list[str]:
    """Command line of dnsmasq: one redirected name, everything else goes to one DNS server."""
    for name in ("dns_redirect_ip", "dns_upstream"):
        if not config[name]:
            raise ValueError(f"option {name} is missing")
    result = [
        "--keep-in-foreground", "--conf-file=/dev/null", "--no-resolv", "--no-hosts", "--user=root", "--pid-file=", "--log-facility=-",
        f"--port={config['dns_port']}",
        f"--server={config['dns_upstream'].replace(':', '#')}",
        f"--address=/{config['dns_name']}/{config['dns_redirect_ip']}",
        # Other record types of this name (IPv6) must not reveal the real server.
        f"--local=/{config['dns_name']}/",
    ]
    return [*result, "--log-queries"] if config["log_level"] == "debug" else result


class DnsServer:
    """Keeps dnsmasq running. Its messages go straight to the log of the app."""

    def __init__(self, app: App) -> None:
        self.app = app
        self.process: subprocess.Popen | None = None
        self.retry = LONG_AGO

    def check(self) -> None:
        """Called regularly."""
        app, c = self.app, self.app.config
        if not c["dns_enabled"]:
            return
        if self.process and self.process.poll() is None:
            if app.dns_status == "starting":
                app.dns_status = f"{c['dns_name']} -> {c['dns_redirect_ip']}, everything else -> {c['dns_upstream']}"
                app.log(f"DNS server: {app.dns_status}")
            return
        if self.process:
            app.log(f"dnsmasq ended with code {self.process.returncode}, next attempt in 30 s", "warning")
            self.process = None
            app.dns_status = "not running, see log"
            self.retry = utcnow() + timedelta(seconds=30)
        if utcnow() < self.retry:
            return
        try:
            self.process = subprocess.Popen(["dnsmasq", *arguments(c)])
            app.dns_status = "starting"
        except (OSError, ValueError) as error:
            app.dns_status = f"not running: {error}"
            self.retry = utcnow() + timedelta(seconds=30)
            app.log(f"DNS server {app.dns_status}", "warning")

    def stop(self) -> None:
        if self.process and self.process.poll() is None:
            self.process.terminate()
