# Changelog

## 1.0.0

- The app is now written in Python instead of PowerShell (Pode). It works as before: zones, settings, names and entities are taken over, nothing has to be set up again.
- The image is much smaller, and 64-bit ARM needs no second base image any more.
- Changed settings take effect faster, because sensors are read again within a second.

## 0.14.0

- New option **Ventilate ahead** in the general settings, off at first. It uses the hourly forecast of a weather service in Home Assistant:
  - Before humid weather, nearly humid rooms are dried while the outdoor air is still dry.
  - Before a hot day, cooling with outdoor air starts up to 2 °C earlier.
- The current operation has two new values: `predrying` and `precooling`.
- A new unit whose house number is not known yet is set up within seconds after its first broadcast, not after 5 minutes.

## 0.13.0

- The web page has two tabs: **Zones** and **General settings**, which are sorted by topic. The log is in the second one.
- Zones are collapsed at first and show their status, airflow and room values. A click opens the program, wanted speeds and settings.
- **New zone** only appears if there are units without a zone.
- The presence mode has a section of its own. Units are removed from a zone in the settings of the zone.

## 0.12.0

- Presence mode: two delays per zone in minutes. It can start only after an entity has been on for a while, and stay active for a while after the last one was switched off. Both are 0 at first, as before.

## 0.11.0

- The quiet mode is now called presence mode. Settings, entity IDs and the names in the API stay the same.
- Lights, groups and device trackers can be chosen for the presence mode, too. It is active while at least one of the chosen entities is on, for example one of several lights.

## 0.10.0

- Runs on 64-bit ARM (aarch64) as well, for example on a Raspberry Pi 4 or 5 or a Home Assistant Green.
- The standalone Docker Compose setup was removed. The app needs Home Assistant OS.

## 0.9.0

- The language can be changed in the web page without a restart. It applies to the page, the names in Home Assistant and the status text.
- New sensor `Status` for every unit and every zone: one sentence that says what it does and why.

## 0.8.2

- Reconnecting with UniFi works with the default options of the integration: units are found by the MAC of their own device.

## 0.8.1

- The web page shows the general settings even while no unit is connected.

## 0.8.0

- Units that do not come back after an outage are disconnected from the Wi-Fi by the controller (UniFi or Omada in Home Assistant, or an own script), so that they connect again. This can be switched off.
- The web page shows missing units, whether they still have Wi-Fi, and a button to reconnect them.

## 0.7.2

- Units that do not come back after a restart of the app are shown as not connected.

## 0.7.1

- A humidity sensor in the field for the temperature is no longer used; the web page offers only matching sensors.
- Cooling only starts from 12 °C outside, so a warm room is not cooled down in winter.
- Drying no longer switches on and off when the outdoor air is nearly as humid as the room.

## 0.7.0

- The reversing interval can be set for every zone; the general interval now goes up to 600 s and is easier to find.
- Outdoor temperature and humidity can be set for every unit. Without own and general sensors, the weather service of Home Assistant is used.

## 0.6.0

- Own zones: the app moves the units itself, only with the modes intake, extraction and off. A humid room blows out while the other rooms of the zone take in fresh air, in every direction.
- Sensors from Home Assistant for every room; without them the sensors of the unit are used.
- Automatic program with summer mode, cooling by night, CO2 and protection against dry, cold and humid outdoor air.
- Wanted fan speed for every unit by day, at twilight, at night and when it has to be quiet (for example a bed sensor).
- Units leave their native zones without internet and can be put back.
- The log in the web page shows the newest messages first.

## 0.5.1

- Preparation for own zones: receives the airflow broadcasts of the units (UDP 45000 to 45015) and shows them in `/api/state`.

## 0.5.0

- With the login of the manufacturer's app, the names and zones of all units are loaded from the cloud. Units are then grouped automatically.

## 0.4.0

- The web page shows master and slaves of a zone as one group, with the values of all units.
- New controls as in the app of the manufacturer: on/off, fan speed, humidity threshold and twilight sensor.
- Units can be renamed and assigned to their master in the web page or in the options.

## 0.3.1

- Port 53 is open by default, so the DNS server only needs its options. If another app such as AdGuard Home uses port 53, clear both ports under "Network".

## 0.3.0

- The DNS server is now dnsmasq instead of own code. The options stay the same.

## 0.2.0

- Optional DNS server: redirects app.ambientika.eu to a configurable address and forwards all other queries to a configurable DNS server.

## 0.1.0

First version: local control server for Ambientika Smart units with MQTT discovery, web page and beep test.
