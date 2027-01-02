# Ambientika Server for Home Assistant

[![Tests](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/tests.yml/badge.svg)](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/tests.yml)

A local control server for **Südwind Ambientika Smart** ventilation units. It takes the place of the manufacturer's cloud: the units connect to this app instead of `app.ambientika.eu`, and Home Assistant gets all entities through MQTT discovery. The units need no internet.

```
Units ──TCP 11000──▶ Ambientika Server ──MQTT──▶ Home Assistant
      ──UDP 45000+─▶        ▲                        │
                            └── room and outdoor ────┘
                                sensors
```

> **Status:** tested automatically with simulated units and a real Home Assistant, and in use with eight real units (firmware 1.1.13 and 1.1.14). This is an unofficial project without any connection to the manufacturer.

## Features

| Feature | In short |
|---|---|
| [Local server](ambientika_server/DOCS.md#setup) | Replaces the cloud; reached through DNS, NAT or a changed address in the unit |
| [Silent commands](ambientika_server/DOCS.md#silent-commands) | Units change their mode without a beep |
| [Own zones](ambientika_server/DOCS.md#own-zones) | Combine any rooms; the app controls direction, rhythm and speed itself |
| [Drying in every direction](ambientika_server/DOCS.md#what-automatic-does) | The humid room blows out, the partner room takes in fresh air |
| [Summer mode and cooling](ambientika_server/DOCS.md#what-automatic-does) | Keeps warm air out and cools with outdoor air when that helps |
| [Room sensors](ambientika_server/DOCS.md#room-sensors) | Humidity, temperature and CO₂ from Home Assistant, otherwise from the unit |
| [Outdoor sensors](ambientika_server/DOCS.md#outdoor-sensors) | Per unit, general, or from the weather service |
| [Wanted fan speed](ambientika_server/DOCS.md#wanted-fan-speed) | Per unit for day, twilight, night and [presence](ambientika_server/DOCS.md#presence-mode), for example while one of several lights is on |
| [Reconnecting lost units](ambientika_server/DOCS.md#units-that-do-not-come-back) | Lets UniFi, Omada or an own script throw a stuck unit out of the Wi-Fi |
| [Built-in DNS server](ambientika_server/DOCS.md#option-b-dns-server-of-the-app) | For routers that cannot redirect names |
| [Web page](ambientika_server/DOCS.md#web-page) | Zones, manual control, all values and the log, in English or German |
| [Entities](ambientika_server/DOCS.md#entities) | Sensors, controls and a status text for every unit and every zone |

## Installation

[![Add the app repository](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2FRobinBeismann%2Fha-ambientika-server)

You need:

- Home Assistant OS on 64-bit hardware: `amd64` (PC, NUC, virtual machine) or `aarch64` (for example Raspberry Pi 4 or 5, Home Assistant Green)
- an MQTT broker, for example the Mosquitto app
- units that were already set up with the manufacturer's app
- a way to redirect the units: DNS, NAT or both

Add the repository, install **Ambientika Server** and follow the [documentation](ambientika_server/DOCS.md). Names and the web page start in German; set the option `language` to `en`, or change it later in the web page.

> **Redirecting with NAT?** When the units and Home Assistant are in the same subnet, a destination NAT rule alone is not enough. Home Assistant would answer the unit directly, and the unit drops the answer. You also need source NAT (masquerade). See [NAT on the router](ambientika_server/DOCS.md#option-c-nat-on-the-router).

## Tests

| Level | What | Run it locally |
|---|---|---|
| Unit | Protocol, zone logic, commands, discovery, app files (pytest) | `pip install -r ambientika_server/requirements.txt -r tests/unit/requirements.txt && pytest tests/unit` |
| End to end | Simulated units ↔ app ↔ Mosquitto ↔ real Home Assistant (pytest) | In a virtual environment with Python 3.14: `pip install -r tests/e2e/requirements.txt && pytest tests/e2e` |

GitHub runs everything on every change, on `amd64` and on `aarch64`. It also runs everything once a week, with the newest Home Assistant and Python. Dependabot proposes updates of the packages, which are tested in the same way. The frames in `tests/fixtures` come from recordings that other projects have published.

## Thanks

The server is written in Python with [aiohttp](https://github.com/aio-libs/aiohttp) and [aiomqtt](https://github.com/empicano/aiomqtt). Up to version 0.14 it was built on [Pode](https://github.com/Badgerati/Pode). The protocol was documented by [sragas/ambientika-local-control](https://github.com/sragas/ambientika-local-control), [alexlenk/ambientika-local-control-ha-addon](https://github.com/alexlenk/ambientika-local-control-ha-addon) and [ambientika-eu/ambientika-local-app](https://github.com/ambientika-eu/ambientika-local-app). The entities follow [SoftwareSchmied/ha-ambientika-ventilation](https://github.com/SoftwareSchmied/ha-ambientika-ventilation).
