# Changelog

## 0.3.1

- Port 53 is open by default, so the DNS server only needs its options. If another app such as AdGuard Home uses port 53, clear both ports under "Network".

## 0.3.0

- The DNS server is now dnsmasq instead of own code. The options stay the same.

## 0.2.0

- Optional DNS server: redirects app.ambientika.eu to a configurable address and forwards all other queries to a configurable DNS server.

## 0.1.0

First version: local control server for Ambientika Smart units with MQTT discovery, web page and beep test.
