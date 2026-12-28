# Ambientika Server

## Einrichtung

1. **Lüfter vorbereiten:** Alle Geräte müssen mit der Südwind-App eingerichtet sein (WLAN, Master/Slave, Zonen). Der Server ändert diese Einrichtung nicht.
2. **MQTT:** Einen Broker einrichten, z. B. die App Mosquitto, und die MQTT-Integration in Home Assistant hinzufügen. Der Server findet diesen Broker selbst.
3. **App starten** und im Protokoll auf `MQTT connected` achten.
4. **DNS umleiten:** Im Router, Pi-hole oder AdGuard `app.ambientika.eu` auf die IP-Adresse von Home Assistant zeigen lassen.
5. **Lüfter etwa 20 Sekunden stromlos schalten.** Sonst bleibt die alte Verbindung zur Cloud bestehen.

Danach erscheinen die Lüfter in der Weboberfläche der App und als Geräte in Home Assistant.

Am besten zuerst mit einem Gerät testen, etwa indem die DNS-Umleitung nur für dessen IP-Adresse gilt.

### DNS-Server der App

Kann der Router keine Namen umleiten, übernimmt das die App. Sie beantwortet nur `app.ambientika.eu` selbst und leitet alle anderen Anfragen unverändert weiter.

1. In der Konfiguration **DNS-Server** einschalten, bei **Umleitung auf** die IP-Adresse von Home Assistant und bei **Weiterleitung an** den bisherigen DNS-Server (meist der Router) eintragen.
2. Unter **Netzwerk** bei `53/udp` und `53/tcp` jeweils `53` eintragen und die App neu starten. Ist Port 53 schon belegt, z. B. durch AdGuard Home, startet die App nicht. Dann die Umleitung besser dort einrichten.
3. Prüfen: `nslookup app.ambientika.eu <IP von Home Assistant>` muss die eingetragene Adresse liefern.
4. Den Lüftern diesen DNS-Server geben: im DHCP-Server des Routers, möglichst nur für die Lüfter. Danach die Lüfter stromlos schalten.

Gilt der DNS-Server für das ganze Netz, hat bei ausgeschaltetem Home Assistant kein Gerät mehr eine Namensauflösung. Der Router darf seine eigenen Anfragen nicht an die App schicken, wenn sie an ihn weiterleitet, sonst entsteht eine Schleife. Im Protokoll steht einmal pro Stunde und Gerät, für wen umgeleitet wurde. Anfragen von öffentlichen IP-Adressen werden ignoriert.

**Solange die Umleitung aktiv ist, funktionieren die Südwind-App, deren Zeitpläne und Cloud-Integrationen für diese Lüfter nicht.** Zeitpläne lassen sich als Automation in Home Assistant anlegen. Zurück zur Cloud: DNS-Eintrag entfernen und den Lüfter stromlos schalten.

## Leise Befehle

Lüfter bestätigen Befehle mit einem Piepton. Die Cloud hängt an Befehle ein Byte mit dem Zeitplan-Status an. Dieser Server kennzeichnet Befehle damit als Zeitplan-Aktion, in der Annahme, dass der Lüfter dann nicht piept. **Ob das stimmt, ist nicht bestätigt.** So lässt es sich prüfen:

1. In der Weboberfläche beim Lüfter **Piep-Test** öffnen.
2. Die vier Kennungen nacheinander senden und zuhören.
3. Die leise Kennung unter **Befehlskennung** auswählen. Sie bleibt gespeichert.

| Kennung | Letztes Byte |
|---|---|
| `none` | fehlt (Befehl mit 13 Byte) |
| `not_available` | 0 |
| `schedule_off` | 1, wie bei normalen Cloud-Befehlen |
| `schedule_on` | 2 |

`auto` verwendet `schedule_on` bei Geräten, die einen Status mit 22 Byte senden (Firmware ab etwa 1.1.13), sonst `none`. Mehrere Änderungen innerhalb von 0,3 Sekunden werden zu einem Befehl zusammengefasst.

## Entitäten

Nur für Master: Klima, Lüftung, Betriebsart, Feuchteziel, Dämmerungssensor (falls vorhanden), Befehlskennung, Filterstatus zurücksetzen.

Für alle Geräte: Temperatur, Luftfeuchtigkeit, Taupunkt, absolute Feuchte, Luftqualität, Filterstatus, Lüfterstufe, Signalstärke, Geräterolle, Firmware, Eingeschaltet, Feuchtealarm, Filter prüfen, Nacht erkannt, Zeitplan, Lokale Verbindung.

Die Betriebsarten heißen wie in der Integration ha-ambientika-ventilation: `smart`, `auto`, `heat_recovery`, `night`, `away`, `surveillance`, `timed_extraction`, `extraction`, `intake`, `master_slave_flow`, `slave_master_flow`, `off`.

Nicht enthalten sind Werte, die es nur in der Cloud gibt (Zeitplan-Kalender, Räume, Häuser), die berechneten Laufzeit- und Energiewerte sowie die Luftrichtung aus den UDP-Broadcasts.

## Optionen

- **Geräte:** Namen je Seriennummer. Die Seriennummer steht in der Weboberfläche und entspricht der MAC-Adresse.
- **Außentemperatur und Außenfeuchte:** Zwei Entitäten aus Home Assistant. Der Modus Smart berücksichtigt das Außenwetter, das sonst die Cloud liefert. Der Server beantwortet damit die regelmäßigen 8-Byte-Anfragen der Lüfter; dass diese das Wetter abfragen, ist eine Vermutung.
- **MQTT:** Nur für einen Broker, den Home Assistant nicht kennt.
- **Protokollstufe `debug`:** Zeigt jeden Frame, hilfreich für Fehlerberichte.
- **Rohbefehle:** Erlaubt `POST api/devices/<Seriennummer>/raw` mit `{"hex": "…"}`.

## Sicherheit

Das Protokoll der Lüfter kennt weder Anmeldung noch Verschlüsselung. Die Ports 11000 und 53 dürfen deshalb nur im eigenen Netz erreichbar sein. Die Weboberfläche ist nur über Home Assistant erreichbar.

## Fehlersuche

- **Kein Lüfter erscheint:** DNS prüfen (`nslookup app.ambientika.eu`), Lüfter stromlos schalten. Manche Router beantworten interne Adressen für fremde Namen nicht (DNS-Rebind-Schutz, z. B. FRITZ!Box); dort eine Ausnahme für `app.ambientika.eu` eintragen.
- **Lüfter erscheint, aber keine Entitäten:** Protokoll auf `MQTT:` prüfen.
- **`Unknown bytes` im Protokoll:** Die Firmware nutzt ein unbekanntes Format. Bitte ein Issue mit diesen Zeilen öffnen.
