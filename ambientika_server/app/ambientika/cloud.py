"""Names and zones from the cloud of the manufacturer. Only reads; nothing is ever changed there."""

from __future__ import annotations

from datetime import timedelta
from typing import Any

from .core import App, clean_serial, utcnow
from .http import RequestError, request
from .units import update_name

MASTER = ("Master", "0")


def parse_houses(houses: Any) -> dict[str, dict[str, str]]:
    """Names and masters from the answer of /House/houses-info.

    Units are searched at any depth, because rooms and zones are nested differently between versions.
    """
    units: dict[str, dict[str, str]] = {}
    for index, house in enumerate(houses if isinstance(houses, list) else [houses], 1):
        queue = [house]
        while queue:
            item = queue.pop(0)
            if isinstance(item, list):
                queue += item
            elif isinstance(item, dict) and item.get("serialNumber"):
                serial = clean_serial(item["serialNumber"])
                if len(serial) != 12:
                    continue
                unit = units.setdefault(serial, {"name": "", "zone": "", "role": ""})
                if item.get("name"):
                    unit["name"] = str(item["name"]).strip()
                if item.get("zoneIndex") is not None:
                    unit["zone"] = f"{index}/{item['zoneIndex']}"
                if item.get("role") is not None:
                    unit["role"] = str(item["role"])
            elif isinstance(item, dict):
                queue += item.values()
    masters = {unit["zone"]: serial for serial, unit in units.items() if unit["zone"] and unit["role"] in MASTER}
    return {
        serial: {
            "name": unit["name"],
            "master": "" if unit["role"] in MASTER else masters.get(unit["zone"], ""),
            "zone": unit["zone"].rpartition("/")[2],
        }
        for serial, unit in units.items()
    }


async def update(app: App) -> None:
    """Read names and zones every 6 hours."""
    c = app.config
    if not (c["cloud_username"] and c["cloud_password"]) or utcnow() < app.cloud_next:
        return
    app.cloud_next = utcnow() + timedelta(hours=6)
    try:
        login = await request("POST", f"{c['cloud_url']}/Users/authenticate", body={"username": c["cloud_username"], "password": c["cloud_password"]})
        token = login.get("jwtToken") if isinstance(login, dict) else None
        if not token:
            raise RequestError("no token received")
        units = parse_houses(await request("GET", f"{c['cloud_url']}/House/houses-info", token=token))
        if not units:
            raise RequestError("the account contains no units")
    except RequestError as error:
        # Never repeat a refused login quickly, the account could be locked.
        if error.status in (400, 401, 403):
            app.log(f"Cloud: login refused ({error.status}), check user name and password", "warning")
            return
        app.cloud_next = utcnow() + timedelta(minutes=10)
        app.log(f"Cloud: names not available: {error}", "warning")
        return
    app.cloud = units
    app.log(f"Cloud: names of {len(units)} units loaded")
    for device in app.devices.values():
        update_name(app, device)
    try:
        app.write_file("cloud.json", units)
    except OSError as error:
        app.log(f"Cloud names could not be saved: {error}", "warning")
