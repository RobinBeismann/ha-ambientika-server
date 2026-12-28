# Changelog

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
