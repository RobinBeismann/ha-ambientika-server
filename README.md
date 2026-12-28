# Ambientika Server für Home Assistant

[![Tests](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/tests.yml/badge.svg)](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/tests.yml)
[![Pode](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/upstream-pode.yml/badge.svg)](https://github.com/RobinBeismann/ha-ambientika-server/actions/workflows/upstream-pode.yml)

Lokaler Steuerungsserver für **Südwind Ambientika Smart** Lüftungsgeräte. Er ersetzt die Cloud des Herstellers: Die Lüfter verbinden sich per DNS-Umleitung mit dieser App statt mit `app.ambientika.eu`, und Home Assistant bekommt alle Entitäten über MQTT Discovery.

*Local control server for Südwind Ambientika Smart ventilation units, built on [Pode](https://github.com/Badgerati/Pode). Set the option `language` to `en` for English names.*

```
Lüfter ──TCP 11000──▶ Ambientika Server ──MQTT──▶ Home Assistant
```

> **Stand:** Automatisch getestet mit simulierten Geräten und einem echten Home Assistant; mit ersten echten Lüftern (Firmware 1.1.13 und 1.1.14) in Betrieb. Inoffizielles Projekt ohne Verbindung zum Hersteller.

## Eigene Zonen

Die App übernimmt auf Wunsch die ganze Regelung: Räume frei zusammenfassen, Sensoren aus Home Assistant nutzen, feuchte Räume abluften und den Partnerraum mit frischer Luft versorgen, im Sommer keine Wärme hereinholen, und je Lüfter eine Wunschstärke für Tag, Dämmerung, Nacht und Ruhe. Die Südwind-Zonen und das Internet sind dafür nicht nötig.

## Installation

[![App-Repository hinzufügen](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2FRobinBeismann%2Fha-ambientika-server)

Voraussetzungen: Home Assistant OS auf x86-64, ein MQTT-Broker (z. B. die App Mosquitto) und Lüfter, die bereits mit der Südwind-App eingerichtet sind.

Die DNS-Umleitung kann der Router übernehmen oder das eingebaute dnsmasq. Alle Schritte stehen in der [Dokumentation](ambientika_server/DOCS.md). Ohne Home Assistant OS läuft der Server auch mit der [docker-compose.yml](docker-compose.yml) direkt auf dem offiziellen Pode-Image.

## Tests

| Ebene | Inhalt | Lokal starten |
|---|---|---|
| Unit | Protokoll, MQTT, Befehlslogik, Discovery, App-Dateien (Pester) | `pwsh tests/Invoke-UnitTests.ps1` |
| End-to-End | Simulierte Lüfter ↔ App ↔ Mosquitto ↔ echtes Home Assistant (pytest) | In einer virtuellen Umgebung mit Python 3.14: `pip install -r tests/e2e/requirements.txt && pytest tests/e2e` |

GitHub führt alles bei jeder Änderung aus. Zusätzlich wird alle sechs Stunden geprüft, ob es ein neues Image `badgerati/pode:latest` gibt; dann laufen alle Tests damit, und bei einem Fehler entsteht ein Issue. Die Testframes in `tests/fixtures` stammen aus veröffentlichten Mitschnitten anderer Projekte.

## Danke

Das Protokoll haben [sragas/ambientika-local-control](https://github.com/sragas/ambientika-local-control), [alexlenk/ambientika-local-control-ha-addon](https://github.com/alexlenk/ambientika-local-control-ha-addon) und [ambientika-eu/ambientika-local-app](https://github.com/ambientika-eu/ambientika-local-app) dokumentiert. Die Entitäten orientieren sich an [SoftwareSchmied/ha-ambientika-ventilation](https://github.com/SoftwareSchmied/ha-ambientika-ventilation).
