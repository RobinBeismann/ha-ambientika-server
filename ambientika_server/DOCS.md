# Ambientika Server

## Einrichtung

1. **Lüfter vorbereiten:** Alle Geräte müssen mit der Südwind-App eingerichtet sein (WLAN, Master/Slave, Zonen). Der Server ändert diese Einrichtung nur bei Lüftern in eigenen Zonen.
2. **MQTT:** Einen Broker einrichten, z. B. die App Mosquitto, und die MQTT-Integration in Home Assistant hinzufügen. Der Server findet diesen Broker selbst.
3. **App starten** und im Protokoll auf `MQTT connected` achten.
4. **DNS umleiten:** Im Router, Pi-hole oder AdGuard `app.ambientika.eu` auf die IP-Adresse von Home Assistant zeigen lassen.
5. **Lüfter etwa 20 Sekunden stromlos schalten.** Sonst bleibt die alte Verbindung zur Cloud bestehen.

Danach erscheinen die Lüfter in der Weboberfläche der App und als Geräte in Home Assistant.

Am besten zuerst mit einem Gerät testen, etwa indem die DNS-Umleitung nur für dessen IP-Adresse gilt.

### DNS-Server der App

Kann der Router keine Namen umleiten, übernimmt das dnsmasq in der App. Es beantwortet nur `app.ambientika.eu` selbst und leitet alle anderen Anfragen unverändert weiter.

1. In der Konfiguration **DNS-Server** einschalten, bei **Umleitung auf** die IP-Adresse von Home Assistant und bei **Weiterleitung an** den bisherigen DNS-Server (meist der Router) eintragen.
2. Die App neu starten. Ist Port 53 schon belegt, z. B. durch AdGuard Home, startet sie nicht. Dann unter **Netzwerk** die Ports `53/udp` und `53/tcp` leeren und die Umleitung in der anderen App einrichten.
3. Prüfen: `nslookup app.ambientika.eu <IP von Home Assistant>` muss die eingetragene Adresse liefern.
4. Den Lüftern diesen DNS-Server geben: im DHCP-Server des Routers, möglichst nur für die Lüfter. Danach die Lüfter stromlos schalten.

**Die Lüfter dürfen keinen zweiten DNS-Server haben.** Beim Neustart oder Update der App ist ihr DNS-Server einige Sekunden weg. Kennt ein Lüfter noch einen anderen, verbindet er sich mit der Cloud des Herstellers und bleibt dort. Am sichersten ist es, den Lüftern im Router den Internetzugang zu sperren oder den Namen direkt im Router umzuleiten. Zurück kommt ein solcher Lüfter, wenn er kurz stromlos war.

Gilt der DNS-Server für das ganze Netz, hat bei ausgeschaltetem Home Assistant kein Gerät mehr eine Namensauflösung. Der Router darf seine eigenen Anfragen nicht an die App schicken, wenn sie an ihn weiterleitet, sonst entsteht eine Schleife. Mit der Protokollstufe `debug` erscheint jede DNS-Anfrage im Protokoll.

**Solange die Umleitung aktiv ist, funktionieren die Südwind-App, deren Zeitpläne und Cloud-Integrationen für diese Lüfter nicht.** Zeitpläne lassen sich als Automation in Home Assistant anlegen. Zurück zur Cloud: DNS-Eintrag entfernen und den Lüfter stromlos schalten.

## Eigene Zonen

Die App steuert die Lüfter selbst und benutzt dafür nur Zuluft, Abluft und Aus. In der Weboberfläche unter **Neue Zone** die Lüfter ankreuzen, die sich gegenseitig ausgleichen sollen. Jede Änderung wird sofort gespeichert.

**Beim ersten Mal wird ein Lüfter aus seiner Südwind-Zone gelöst.** Das geht ohne Internet; das Gerät piept dabei einmal. Danach arbeitet jeder Lüfter allein. Folgen einem Master noch Slaves, die nicht in einer eigenen Zone sind, verlieren sie ihren Takt; am besten alle Lüfter einer Südwind-Zone gemeinsam übernehmen.

**Zurück:** Lüfter aus der Zone entfernen und unter **Einstellungen** die alte Rolle und Zone zurückstellen. Die Rolle merkt sich die App, die Zonennummer nur mit Cloud-Login.

### Was „Automatisch“ macht

Die erste zutreffende Zeile gilt:

| Lage | Verhalten |
|---|---|
| Ab Sommertemperatur (23 °C) und draußen mindestens 1 °C wärmer | Pause. Ist ein Raum feucht oder die Luft schlecht, wird pendelnd gelüftet |
| Ein Raum ist zu feucht | Er bläst dauerhaft ab, die anderen ziehen frische Luft an |
| Alle Räume sind zu feucht | Der trockenste zieht Luft an, die anderen blasen ab |
| CO₂ über der Grenze | Pendeln mit einer Stufe mehr |
| Raum mindestens 24 °C, draußen 2 °C kühler, aber mindestens 12 °C | Kühle Luft strömt in den wärmsten Raum |
| Raum unter 35 % Feuchte | Pendeln mit niedriger Stufe |
| Sonst | Gegenläufiges Pendeln, Wechsel im eingestellten Pendelintervall |

Entfeuchtet wird nur, wenn die Außenluft mindestens 0,8 g/m³ weniger Wasser enthält als die Raumluft, und so lange, bis der Unterschied unter 0,2 g/m³ sinkt. Dafür braucht die App Außentemperatur und Außenfeuchte (siehe unten); ohne sie entfallen auch Sommerbetrieb und Kühlen. Eine Richtung bleibt mindestens 10 Minuten. Nach zwei Stunden Entfeuchten folgen 30 Minuten Pendeln. In Räume unter 16 °C strömt keine direkte Außenluft.

### Sensoren

Je Lüfter lassen sich mehrere Feuchtesensoren (der höchste Wert zählt), ein Temperatur- und ein CO₂-Sensor aus Home Assistant wählen. Fehlt ein Sensor, ist er nicht verfügbar oder misst er etwas anderes (Prozent statt Grad), gilt der des Lüfters. Dieser misst aber den Luftstrom und sagt bei Zuluft nichts über den Raum. Die App wertet ihn deshalb nur bei Abluft aus. Während ein Raum länger Zuluft bekommt, bemerkt nur ein Sensor aus Home Assistant, dass er feucht wird.

**Außentemperatur und Außenfeuchte** sucht die App getrennt in dieser Reihenfolge und nimmt die erste Quelle, die einen Wert liefert:

1. Sensor beim Lüfter (**Sensoren und Grenzen**)
2. Sensor in den **allgemeinen Einstellungen**
3. erster Wetterdienst (`weather.…`) in Home Assistant

Die Lüfter selbst haben keinen Außensensor. Ihr einziger Sensor zeigt auch nach langer Zuluft eine Mischung mit der Raumluft (gemessen: 13 °C bei 9 °C draußen und 19 °C im Raum) und wird dafür nicht verwendet.

### Sprache und Statustext

Die Sprache (Deutsch oder Englisch) steht in den **allgemeinen Einstellungen** und gilt sofort für die Weboberfläche, die Namen in Home Assistant und den Statustext. Solange dort nichts gewählt ist, gilt die Option `language` der App.

Jeder Lüfter und jede Zone hat in Home Assistant einen Sensor **Status**, zum Beispiel „Lüftet schwach, weil die Luft trocken ist · jetzt: Nacht“. Der Text hängt von der Sprache ab. Für Automationen ist deshalb **Aktueller Betrieb** der Zone besser geeignet, dessen Werte gleich bleiben.

### Pendelintervall

Wie lange die Lüfter in eine Richtung blasen, steht in den **allgemeinen Einstellungen** (50 bis 600 s, Standard 70 s). Eine Zone kann in ihren Einstellungen davon abweichen. Der Richtungswechsel selbst dauert etwa 10 s.

### Wunschstärke

Pro Lüfter gibt es je eine Stufe (oder Aus) für Tag, Dämmerung, Nacht und Ruhe.

- **Tageszeit:** Standard ist die Sonnenhöhe aus `sun.sun` (Dämmerung unter 0°, Nacht unter −6°). Möglich ist auch ein Helligkeitssensor mit eigenen Grenzen, allgemein oder je Zone. Der Dämmerungssensor der Lüfter ist nur in Smart und Automatik einstellbar und wird nicht verwendet.
- **Ruhe:** Gilt, solange einer der gewählten Sensoren an ist, z. B. die Bettbelegung, und geht jeder Tageszeit vor.
- Stärker als gewünscht laufen die Lüfter nur am Tag, bei Feuchte oder schlechter Luft; das lässt sich abschalten.

### Lüfter kommen nach einem Ausfall nicht zurück

Die Lüfter verbinden sich immer selbst mit dem Server; die App kann sie nicht anrufen. Nach einem Ausfall von Netz oder Home Assistant bleiben manche an einer toten Verbindung oder an der Cloud des Herstellers hängen. Fehlt ein Lüfter länger als 5 Minuten (einstellbar), lässt die App ihn deshalb vom WLAN-Controller trennen. Danach meldet er sich neu an. Klappt es nicht, wiederholt sie das mit wachsenden Pausen bis zu einer Stunde.

- **auto:** nutzt die Integration **UniFi Network** oder **TP-Link Omada** in Home Assistant. Die Standardoptionen der Integration genügen. Das UniFi-Konto braucht Schreibrechte (Administrator der Site); mit reinen Leserechten schlägt das Trennen fehl.
- **script.name:** eigenes Skript für andere Controller. Es bekommt `mac`, `serial` und `name`.
- **off:** abgeschaltet.

**Dauerhafte Lösung ohne Umweg über DNS:** Die Serveradresse lässt sich im Lüfter selbst ändern, einmal je Gerät über Bluetooth. Der Lüfter meldet sich dort als `VMC_<MAC>`. In die Characteristic `0000c302-0000-1000-8000-00805f9b34fb` nacheinander `H_<IP von Home Assistant>:11000`, `S_<WLAN-Name>` und `P_<WLAN-Passwort>` schreiben. Eine Meldung „invalid length“ ist dabei normal. Zurück geht es mit `H_app.ambientika.eu:11000`. Das stammt aus den Projekten alexlenk/ambientika-local-control-ha-addon und ambientika-local-app und wurde hier noch nicht getestet. Home Assistant braucht dann eine feste IP-Adresse.

Das Trennen ersetzt nicht die Sperre des Internetzugangs: Solange die Lüfter einen zweiten DNS-Server erreichen, können sie bei jedem Neustart zur Cloud wechseln.

### Gut zu wissen

- Beim Pendeln sendet die App bei jedem Wechsel, ab Werk alle 70 Sekunden, einen leisen Befehl, also rund 1200 am Tag und Lüfter. Ob die Geräte dabei jedes Mal etwas dauerhaft speichern, ist nicht bekannt. Ein längerer Wechsel verringert die Zahl, aber auch die Wärmerückgewinnung.
- Wird die App beendet, schaltet sie die Lüfter auf ihre eigene Wärmerückgewinnung. Fällt Home Assistant plötzlich aus, bleiben sie in der letzten Richtung, bis die App wieder läuft.
- Die tatsächliche Luftrichtung und die Hausnummer liest die App aus den Rundsendungen der Lüfter (UDP 45000 bis 45015). Dafür müssen sie im selben Netz sein wie Home Assistant. Ohne diese Daten lassen sich Lüfter nicht aus Südwind-Zonen lösen.
- Im Programm **Manuell** sind die Lüfter der Zone wieder einzeln bedienbar.

## Gruppen

Für Lüfter ohne eigene Zone:

Die Weboberfläche zeigt einen Master zusammen mit seinen Slaves. Die Lüfter melden weder ihren Namen noch, zu welchem Master sie gehören; beides kennt nur die Cloud des Herstellers.

**Automatisch:** In der Konfiguration E-Mail und Passwort der Südwind-App eintragen. Die App lädt dann Namen und Zonen aller Lüfter beim Start und danach alle sechs Stunden. Sie liest dort nur und speichert das Ergebnis, damit Namen auch ohne Internet bleiben. Das Passwort liegt in der Konfiguration der App und wird nur an `app.ambientika.eu` gesendet.

**Ohne Login:** Unter **Einstellungen** beim Slave einmalig den Master auswählen oder ihn in der Option **Geräte** eintragen. Die Zuordnung ist nur für die Anzeige; welchem Master ein Slave wirklich folgt, legt die Einrichtung in der Südwind-App fest.

## Bedienung

Wie in der Südwind-App lassen sich je nach Betriebsart verschiedene Werte einstellen:

| Betriebsart | Einstellbar |
|---|---|
| Smart | Dämmerungssensor |
| Automatik | Feuchteschwelle, Dämmerungssensor |
| Überwachung | Feuchteschwelle |
| Wärmerückgewinnung, Abluft, Zuluft, beide Durchfluss-Arten | Lüfterstufe |
| Nacht, Außer Haus, zeitgesteuerte Abluft | – |

## Leise Befehle

Lüfter bestätigen Befehle mit einem Piepton. Die Cloud hängt an Befehle ein Byte mit dem Zeitplan-Status an. Dieser Server kennzeichnet Befehle damit als Zeitplan-Aktion, in der Annahme, dass der Lüfter dann nicht piept. **Mit Firmware 1.1.13 ist das bestätigt.** Piept ein Gerät trotzdem, hilft dieser Test:

1. In der Weboberfläche beim Lüfter **Einstellungen** öffnen.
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

Lüfter in eigenen Zonen haben statt der Bedienelemente vier Wunschstufen und die Luftrichtung. Jede Zone ist ein eigenes Gerät mit Programm, aktuellem Betrieb, Tageszeit und Ruhe.

Nicht enthalten sind Werte, die es nur in der Cloud gibt (Zeitplan-Kalender, Räume, Häuser) und die berechneten Laufzeit- und Energiewerte.

## Optionen

- **Geräte:** Name und bei Slaves der Master, je Seriennummer. Vorrang haben Werte aus der Weboberfläche, danach die aus der Cloud. Die Seriennummer steht in der Weboberfläche und entspricht der MAC-Adresse.
- **Außentemperatur und Außenfeuchte:** Zwei Entitäten aus Home Assistant, auch für eigene Zonen, solange dort keine anderen eingetragen sind. Der Modus Smart berücksichtigt das Außenwetter, das sonst die Cloud liefert. Der Server beantwortet damit die regelmäßigen 8-Byte-Anfragen der Lüfter; dass diese das Wetter abfragen, ist eine Vermutung.
- **MQTT:** Nur für einen Broker, den Home Assistant nicht kennt.
- **Protokollstufe `debug`:** Zeigt jeden Frame, hilfreich für Fehlerberichte.
- **Rohbefehle:** Erlaubt `POST api/devices/<Seriennummer>/raw` mit `{"hex": "…"}`.

## Sicherheit

Das Protokoll der Lüfter kennt weder Anmeldung noch Verschlüsselung. Die Ports 11000, 53 und 45000 bis 45015 dürfen deshalb nur im eigenen Netz erreichbar sein. Die Weboberfläche ist nur über Home Assistant erreichbar.

## Fehlersuche

- **Kein Lüfter erscheint:** DNS prüfen (`nslookup app.ambientika.eu`), Lüfter stromlos schalten. Manche Router beantworten interne Adressen für fremde Namen nicht (DNS-Rebind-Schutz, z. B. FRITZ!Box); dort eine Ausnahme für `app.ambientika.eu` eintragen.
- **Lüfter erscheint, aber keine Entitäten:** Protokoll auf `MQTT:` prüfen.
- **`Unknown bytes` im Protokoll:** Die Firmware nutzt ein unbekanntes Format. Bitte ein Issue mit diesen Zeilen öffnen.
