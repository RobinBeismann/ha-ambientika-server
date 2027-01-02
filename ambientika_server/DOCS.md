# Ambientika Server

**Contents:** [Setup](#setup) · [Redirecting the units](#redirecting-the-units) · [Own zones](#own-zones) · [Units that do not come back](#units-that-do-not-come-back) · [Web page](#web-page) · [Units without an own zone](#units-without-an-own-zone) · [Silent commands](#silent-commands) · [Entities](#entities) · [Options](#options) · [API](#api) · [Security](#security) · [Troubleshooting](#troubleshooting)

## Setup

1. **Prepare the units.** Every unit must be set up with the manufacturer's app once, so that it knows your Wi-Fi.
2. **MQTT.** Set up a broker, for example the Mosquitto app, and add the MQTT integration in Home Assistant. The server finds this broker by itself.
3. **Start the app** and look for `MQTT connected` in its log.
4. **Redirect the units** to Home Assistant, see the next section.
5. **Take the units off the power for about 20 seconds.** Otherwise the old connection to the cloud stays open.

The units then appear in the web page of the app and as devices in Home Assistant. It is best to start with one unit.

**While the redirect is active, the manufacturer's app, its schedules and all cloud integrations do not work for these units.** Schedules can be made as automations in Home Assistant. To go back to the cloud, remove the redirect and take the unit off the power for a moment.

## Redirecting the units

A unit opens a connection to `app.ambientika.eu`, TCP port 11000. This connection has to end at Home Assistant. Give Home Assistant a fixed IP address first. The options can be combined: DNS is the easiest, and NAT also catches units that ask another DNS server.

### Option A: DNS on the router

Let the name `app.ambientika.eu` point to the IP address of Home Assistant, in the router, Pi-hole or AdGuard Home.

Check it: `nslookup app.ambientika.eu` must return the address of Home Assistant.

### Option B: DNS server of the app

If the router cannot redirect names, dnsmasq inside the app does it. It answers only `app.ambientika.eu` itself and forwards every other query unchanged.

1. In the configuration switch on **DNS server**. Enter the IP address of Home Assistant in **DNS: redirect to**, and your present DNS server (usually the router) in **DNS: forward to**.
2. Restart the app. It does not start if another app such as AdGuard Home already uses port 53. In that case clear the ports `53/udp` and `53/tcp` under **Network** and set up the redirect in the other app.
3. Check it: `nslookup app.ambientika.eu <IP of Home Assistant>` must return the address you entered.
4. Give this DNS server to the units, in the DHCP server of the router and if possible only for the units. Then take the units off the power for a moment.

Please note:

- **The units must not know a second DNS server.** While the app restarts or updates, its DNS server is away for a few seconds. A unit that knows another one connects to the manufacturer's cloud and stays there. Prevent this with NAT (option C) or by blocking internet access for the units.
- If the whole network uses this DNS server, no device can resolve names while Home Assistant is off.
- The router must not send its own queries to the app when the app forwards to the router. That would be a loop.
- With the log level `debug`, every DNS query appears in the log.

### Option C: NAT on the router

The router rewrites every connection to the cloud, no matter which DNS server a unit has asked. The router must be able to change the destination of outgoing connections. Many routers for home use cannot do that.

You need **two rules** when the units and Home Assistant are in the same subnet:

| Rule | Match | Change |
|---|---|---|
| 1. Destination NAT | from the units, to any address, TCP port 11000, not from Home Assistant | destination becomes `<Home Assistant>:11000` |
| 2. Source NAT (masquerade) | from the units, to `<Home Assistant>`, TCP port 11000 | source becomes the address of the router |

**Why the second rule?** With destination NAT alone, Home Assistant sees the unit as the sender and answers it directly, without the router. The unit has asked the cloud address but gets an answer from the address of Home Assistant, so it drops the answer and no connection is made. This is known as hairpin NAT or NAT loopback. With the second rule the answer goes back through the router.

Example for a Linux router, with the network `192.168.1.0/24` on the interface `br0` and Home Assistant at `192.168.1.10`:

```bash
iptables -t nat -A PREROUTING  -i br0 -p tcp --dport 11000 ! -s 192.168.1.10 -j DNAT --to-destination 192.168.1.10:11000
iptables -t nat -A POSTROUTING -o br0 -p tcp --dport 11000 -s 192.168.1.0/24 -d 192.168.1.10 -j MASQUERADE
```

Notes:

- **Match the port, not the cloud address.** The manufacturer has changed the address before: `185.214.203.87` and `195.39.253.2` are both known.
- A redirected unit is shown with the address of the router. That is fine, because the app knows units by their serial number.
- An open connection to the cloud stays as it is. The rule only takes effect once the unit connects again, for example after a power cut or after leaving the Wi-Fi.
- **Test:** from another computer in the same subnet, run `Test-NetConnection 195.39.253.2 -Port 11000` (Windows) or `nc -vz 195.39.253.2 11000`. It must succeed, **and** the counter of the NAT rule must go up. If the counter stays the same, you have reached the real cloud.
- **Different subnets:** if the units are in their own subnet or VLAN, the second rule is not needed, but the firewall has to allow the connection. Their airflow broadcasts do not reach Home Assistant from there, though. Without them, units cannot join an own zone, see [Requirements](#requirements-and-limits).

### Option D: change the address in the unit

The address of the server is stored in the unit and can be changed once over Bluetooth. After that the unit needs neither DNS nor NAT.

1. Connect to the device `VMC_<MAC>` with a Bluetooth LE app.
2. Write these values one after the other to the characteristic `0000c302-0000-1000-8000-00805f9b34fb`: `H_<IP of Home Assistant>:11000`, `S_<name of the Wi-Fi>`, `P_<password of the Wi-Fi>`. The message "invalid length" is normal.
3. To go back, write `H_app.ambientika.eu:11000` in the same way.

This procedure comes from the projects alexlenk/ambientika-local-control-ha-addon and ambientika-eu/ambientika-local-app. It has not been tested here.

## Own zones

The app can control the units completely by itself. You combine rooms as you like, and the app decides in which direction and how strongly every unit blows. For this it uses only the modes intake, extraction and off; Smart and Automatic of the units are not used. The native zones of the manufacturer are not needed.

### Creating a zone

1. In the web page, tick the units that shall balance each other under **New zone**, for example bathroom and office.
2. Give the zone a name and press **Create zone**.
3. Choose sensors and wanted fan speeds for every unit. Every change is saved at once.

**The first time, a unit is taken out of its native zone.** This works without internet, and the unit beeps once. After that it works on its own. Slaves that stay behind lose their master and with it their rhythm, so move all units of a native zone together.

**Going back:** remove the unit from the zone, open its **Settings** and use **Put back** with the old role and zone number. The app remembers the role. It knows the zone number only if you have entered the login of the manufacturer's app.

### Programs

| Program | What it does |
|---|---|
| **Automatic** | Decides from the sensors, see below |
| **Reverse only** | Always reverses with heat recovery, whatever the sensors say |
| **Off** | All units of the zone are off |
| **Manual** | The app stays out; every unit can be controlled one by one |

### What Automatic does

The first line that applies is used:

| Situation | What happens |
|---|---|
| The rooms have at least the summer temperature (23 °C), and it is at least 1 °C warmer outside | The units pause, so that no warm air comes in. If a room is humid or its air is bad, they reverse, which brings in less heat than a constant flow |
| A room is too humid | It blows out all the time, and the other rooms take in fresh air. This works in every direction |
| All rooms are too humid | The driest room takes in air, all others blow out. The direction only changes when another room is at least 5 % drier |
| CO₂ is above the limit | The units reverse, one speed higher |
| The rooms are at least 1 °C above the summer temperature, and it is at least 2 °C cooler outside, but not below 12 °C | Cool air flows into the warmest rooms and leaves through the others |
| A room is too humid, but the outdoor air holds no less water | The units reverse at low speed, because more air would only bring in more water |
| A room is nearly too humid, and the forecast says that drying will not be possible for hours ([Ventilate ahead](#ventilate-ahead)) | The room is dried early, at the wanted speed |
| A hot day is coming, and the night air is cool ([Ventilate ahead](#ventilate-ahead)) | Cooling starts up to 2 °C earlier |
| A room is below 35 % humidity | The units reverse at low speed |
| Otherwise | The units reverse in opposite directions |

The limits have some play, so that the units do not switch all the time:

- **Drying** starts at 65 % and ends below 58 %. Both values can be set for every unit.
- **Outdoor air** must hold at least 0.8 g/m³ less water than the air of the room for drying to start. Drying stops when the difference falls below 0.2 g/m³. The app compares absolute humidity, because cold air with 95 % can still be much drier than a warm room with 60 %.
- **Direction:** when all rooms are humid, a direction lasts at least 10 minutes.
- **Long drying:** after two hours the units reverse for 30 minutes.
- **Cold rooms:** below 16 °C, a room gets no direct outdoor air; the units reverse instead.
- **CO₂:** the limit is 1000 ppm. The higher speed ends below 80 % of it.
- **Dry air:** the low speed ends at 38 %.

A zone with a single unit works as well. That unit reverses alone and blows out when its room is humid.

### Reversing

The units blow in one direction for a while and then in the other. Their ceramic core stores the heat of the outgoing air and gives it to the incoming air. Neighbours in the list of a zone work in opposite directions, so that the pressure in the house stays even.

The **reversing interval** is in the general settings: 50 to 600 seconds, 70 by default. A zone can have its own interval. A shorter interval keeps the temperature steadier, a longer one needs fewer commands but recovers less heat. The change of direction itself takes about 10 seconds. The rhythm follows the clock, so it is the same in all zones with the same interval and stays the same after a restart.

### Room sensors

Every unit can have these sensors from Home Assistant, under **Sensors and limits**:

- **Humidity:** one or more sensors. The highest value counts, so a room without a unit can be included as well.
- **Temperature:** used for summer mode, cooling, cold rooms and absolute humidity.
- **CO₂ in ppm:** without this sensor, the air quality of the unit is used if it reports one.

The app falls back to the sensor of the unit if no sensor is chosen, if the sensor is not available, or if it measures something else, for example per cent in the field for the temperature. Values are read every 10 seconds.

**The sensor of a unit sits in the airflow.** During intake it says nothing about the room, so the app reads it only while the unit blows out. While a room gets fresh air for a long time, only a sensor from Home Assistant notices that it becomes humid.

### Outdoor sensors

Outdoor temperature and humidity are needed for drying with the right air, summer mode and cooling. The app looks for each of the two values in this order and takes the first source that has one:

1. the sensor of the unit entry (**Sensors and limits**)
2. the sensor in the **general settings**
3. the first weather service (`weather.…`) in Home Assistant

An own sensor for a unit is useful if, for example, one side of the house is in the sun. Without any source the app dries whenever a room is humid, and summer mode and cooling are not available.

The units have no outdoor sensor. Even after a long intake, their only sensor shows a mix with the air of the room. We measured 13 °C with 9 °C outside and 19 °C in the room.

### Ventilate ahead

With **Use the weather forecast** in the general settings, Automatic also looks at the next 24 hours. The option is off at first. It needs a weather service in Home Assistant with hourly values for temperature and humidity, for example Met.no. Without a choice the first one is used. The app reads the forecast every 30 minutes and shows its highest values below the option.

| | Starts when | Ends when |
|---|---|---|
| **Drying early** | A room is at most 6 % below its limit for drying (59 % by default), the outdoor air holds at least 1.5 g/m³ less water than the room, and for at least 6 of the next 24 hours it will be too humid outside for drying | The room is 6 % below the lower limit (52 % by default), or the difference falls below 0.5 g/m³ |
| **Cooling early** | The forecast reaches 2 °C above the summer temperature (25 °C by default), the rooms are at most 1 °C below the summer temperature, and it is at least 2 °C cooler outside, but not below 12 °C. The outdoor air must not be clearly more humid than the rooms. Cooling must be allowed in the zone | The rooms are 2 °C below the summer temperature, or it is no longer cool enough outside |

- **The forecast only adds something.** It never delays drying, and bad air comes first as well.
- Both run at the wanted speed, never faster.
- Do not expect much: the units move little air, and walls and furniture give moisture and heat back. In winter the outdoor air is nearly always dry enough, so nothing changes then.
- Without a forecast, or when it is older than 6 hours, the zones work as they do without the option.

### Wanted fan speed

Every unit has a wanted speed for four situations: off, low, medium or high.

| Situation | When |
|---|---|
| **Day** | The sun is above the horizon |
| **Twilight** | The sun is less than 6° below the horizon |
| **Night** | The sun is lower than that |
| **Presence** | At least one of the chosen entities is on. This comes before the time of day, see [Presence mode](#presence-mode) |

- The time of day comes from `sun.sun`. A brightness sensor in lux with your own limits works as well, for all zones or for one zone. A new time of day must last one minute, so that a cloud or a lamp changes nothing.
- The twilight sensor of the units is not used, because it can only be set in Smart and Automatic.
- By day, humid or bad air raises the speed by one step. This can be switched off for every zone. At twilight, at night and in presence mode, the units never run faster than wanted.

### Presence mode

Under **Presence mode** in the zone you choose any number of entities. The mode is active while **at least one** of them is on, and it ends when all of them are off. Every unit of the zone then runs at its wanted speed for **Presence**, whatever the time of day.

- Suitable are lights, groups, presence, motion and bed sensors, switches, input booleans, schedules, persons and device trackers. The states `on`, `home`, `occupied`, `detected`, `true` and `1` count as on.
- Example: with the ceiling light, the floor lamp and the reading lamp of the living room, the zone is in presence mode as soon as one of the three is switched on.
- Two delays in minutes, from 0 to 240, both 0 at first:
  - **Start after:** an entity must be on for this time before the mode starts. A light that is switched on briefly then changes nothing.
  - **Stay active for:** the mode continues for this time after the last entity was switched off. If one comes on again in the meantime, the time starts anew. This suits motion sensors and short absences.
- After a start of the app the first value counts at once, without a delay.
- An entity that is not available counts as off. Without any entity the mode is never used.
- In the API and in the entity IDs of older installations the mode is still called `quiet`.

### Status text

Every unit and every zone has a sensor **Status** with one sentence that says what happens and why, for example "Low speed, because the air is dry · now: Night". When a zone dries, the text names the rooms that blow out. If only one unit is off because of its wanted speed, only this unit says so.

The text depends on the language. For automations, use **Current operation** of the zone. Its values always stay the same:

`starting`, `manual`, `off`, `pendulum`, `humidity`, `humidity_hot`, `humidity_pause`, `humid_outside`, `air_quality`, `heat_protection`, `cooling`, `dry`, `cold`

### Requirements and limits

- **Same subnet.** The app learns the real airflow and the number of the house from broadcasts of the units (UDP 45000 to 45015). They only arrive if the units and Home Assistant are in the same subnet. Without the number of the house, the app cannot take a unit out of its native zone.
- **Up to 16 units**, because there are only 16 zone numbers.
- **Many commands.** The app sends one silent command for every change of direction. With 70 seconds, that is about 1200 a day for every unit. It is not known whether the units store something permanently each time. A longer interval reduces the number.
- **When the app stops,** it switches the units to their own heat recovery first. If Home Assistant fails suddenly, they keep their last direction until the app runs again.

## Units that do not come back

Units always connect by themselves; the app cannot call them. After a failure of the network or of Home Assistant, some stay with a dead connection or with the manufacturer's cloud. If a unit is missing for more than 5 minutes, the app lets the Wi-Fi controller disconnect it. The unit then connects again. If this does not help, the app repeats it with growing pauses of up to one hour. It takes one unit at a time and waits while its own DNS server is not running.

Set **Reconnect missing units** in the general settings:

| Value | What it does |
|---|---|
| `auto` | Uses the integration **UniFi Network** or **TP-Link Omada** of Home Assistant. Their default options are enough. The UniFi account must be an administrator of the site, because an account that can only read cannot disconnect clients |
| `script.<name>` | Calls your own script for any other controller, with the variables `mac`, `serial` and `name` |
| `off` | Does nothing |

**Reconnect after** sets the waiting time, from 2 to 60 minutes.

After two minutes, a missing unit appears at the top of the web page. The page says whether the unit still has Wi-Fi and is only connected to somebody else, and it has a button to disconnect it at once.

This only repairs the result. To keep units away from the cloud, use [NAT](#option-c-nat-on-the-router) or block their internet access.

## Web page

Open it with **Open web UI** or from the sidebar. It has two tabs.

**Zones** shows, from top to bottom:

- **Missing units**, if there are any.
- **Zones**, collapsed at first, with status, airflow and room values. Click a zone to open it. Inside are the program, the wanted speeds and sensors of every unit, the presence mode, the settings of the zone (name, units, interval, limits, deleting), all values, and the names of the units.
- **New zone**, if there are units without a zone.
- **Units without a zone** with their manual controls.

**General settings** apply to all zones: outdoor air, time of day, ventilation (reversing interval, summer and minimum temperature), [ventilating ahead](#ventilate-ahead), connection (reconnecting) and language. The **log** is below them, newest messages first.

The **language** (English or German) is in the general settings. It applies at once to the page, the names in Home Assistant and the status text; the entity IDs stay the same. Until you choose one there, the option `language` of the app is used.

## Units without an own zone

These units keep their native zones and are controlled by hand, as in the manufacturer's app.

### Groups and names

The web page shows a master together with its slaves. The units report neither their name nor their master; only the manufacturer's cloud knows both.

- **Automatically:** enter e-mail and password of the manufacturer's app in the configuration. The app loads the names and zones of all units at the start and every six hours. It only reads, and it keeps the result, so that names also stay without internet. The password is stored in the configuration of the app and is only sent to `app.ambientika.eu`.
- **Without a login:** choose the master once in the **Settings** of the slave, or enter it in the option **Units**. This is for display only. Which master a slave really follows was decided in the manufacturer's app.

### Controls

Which values can be set depends on the operating mode, as in the manufacturer's app:

| Operating mode | Can be set |
|---|---|
| Smart | Twilight sensor |
| Automatic | Humidity threshold, twilight sensor |
| Surveillance | Humidity threshold |
| Heat recovery, extraction, intake, both flow modes | Fan speed |
| Night, away, timed extraction | – |

Slaves follow their master and have no controls.

## Silent commands

Units confirm commands with a beep. The cloud adds one byte with the state of the schedule to its commands. This server uses it to mark commands as actions of a schedule, and the units then stay silent. **This is confirmed with firmware 1.1.13 and 1.1.14.** If a unit beeps anyway, this test helps:

1. Open the **Settings** of the unit in the web page. The unit must not be controlled by a zone at that moment.
2. Send the four flags one after the other and listen.
3. Choose the silent one as **Command flag**. It stays saved.

| Flag | Last byte |
|---|---|
| `none` | missing (command with 13 bytes) |
| `not_available` | 0 |
| `schedule_off` | 1, as in normal commands of the cloud |
| `schedule_on` | 2 |

`auto` uses `schedule_on` for units that send a status with 22 bytes (firmware from about 1.1.13), otherwise `none`. Several changes within 0.3 seconds become one command.

Taking a unit out of its native zone, or putting it back, probably beeps once. No silent way is known for that.

## Entities

All entities appear by themselves through MQTT discovery.

**Every unit:**

| Entity | Meaning |
|---|---|
| Temperature, humidity | Sensors in the airflow of the unit |
| Dew point, absolute humidity | Calculated from both |
| Air quality | From very good to bad, if the unit reports it |
| Fan speed | Present speed |
| Operating mode (reported) | Mode that the unit reports |
| Power | On or off |
| Humidity alarm | Set by the unit |
| Filter status, check filter | State of the filter, and whether it needs attention |
| Night detected | Twilight sensor of the unit |
| Local connection | Whether the unit is connected to this server |
| Signal strength, device role, schedule | For diagnosis |
| Last operating mode, firmware versions | For diagnosis, switched off at first |

**Units in an own zone, in addition:** status, airflow (from the broadcasts, so it shows what the fan really does) and the four wanted speeds.

**Masters that are not controlled by a zone, in addition:** climate, ventilation (fan), operating mode, humidity target and, if the unit has one, twilight sensor.

**All masters:** command flag and reset filter status.

**Every zone** is a device of its own with program, status, current operation, time of day and presence mode.

The operating modes have the same names as in the integration ha-ambientika-ventilation: `smart`, `auto`, `heat_recovery`, `night`, `away`, `surveillance`, `timed_extraction`, `extraction`, `intake`, `master_slave_flow`, `slave_master_flow`, `off`.

Not included are values that only the cloud has (calendar of the schedules, rooms, houses) and calculated running times and energy.

## Options

| Option | Meaning |
|---|---|
| `language` | Language of the names and the web page, until you choose one in the web page |
| `silent_commands` | Marks commands as actions of a schedule, see [Silent commands](#silent-commands) |
| `devices` | Name and, for slaves, the master of every serial number. The serial number is the MAC address. Values from the web page come first, then those from the cloud, then these |
| `cloud_username`, `cloud_password` | Optional login of the manufacturer's app, only for names and zones |
| `dns_enabled`, `dns_redirect_ip`, `dns_upstream` | [DNS server of the app](#option-b-dns-server-of-the-app) |
| `weather_temperature_entity`, `weather_humidity_entity` | Outdoor sensors. They answer the regular 8-byte requests of the units; that these ask for the weather is an assumption. Own zones use them too, as long as no others are chosen in the general settings |
| `mqtt_host`, `mqtt_port`, `mqtt_username`, `mqtt_password` | Only for a broker that Home Assistant does not know |
| `log_level` | `debug` shows every frame, which helps with error reports |
| `enable_raw_commands` | Allows any frame through the API, for experiments only |

Zones and settings from the web page are stored in the data folder of the app and are part of its backup.

## API

The web page uses these addresses. All `POST` requests need JSON.

| Address | Meaning |
|---|---|
| `GET /health` | Whether the app works |
| `GET /api/state` | Everything the web page shows |
| `GET /api/entities` | Entities of Home Assistant for the input fields |
| `POST /api/zones` | Replaces all zones and general settings |
| `POST /api/reconnect/<serial>` | Disconnects a missing unit from the Wi-Fi |
| `POST /api/devices/<serial>/command` | Changes a unit without a zone, for example `{"operating_mode": "intake"}` |
| `POST /api/devices/<serial>/settings` | Name, master and command flag |
| `POST /api/devices/<serial>/test` | Beep test, `{"flag": "schedule_on"}` |
| `POST /api/devices/<serial>/filter-reset` | Resets the filter status |
| `POST /api/devices/<serial>/native` | Puts a unit back, `{"role": "master", "zone": "0"}` |
| `POST /api/devices/<serial>/raw` | Sends any frame, `{"hex": "…"}`, only with `enable_raw_commands` |

## Security

The protocol of the units has neither a login nor encryption. The ports 11000, 53 and 45000 to 45015 must therefore only be reachable from your own network. The web page is only reachable through Home Assistant.

## Troubleshooting

- **No unit appears:** check the redirect, then take the unit off the power for a moment. Some routers do not answer foreign names with internal addresses (DNS rebind protection, for example FRITZ!Box); add an exception for `app.ambientika.eu` there.
- **NAT is set up, but no unit connects:** usually the second rule is missing, see [NAT on the router](#option-c-nat-on-the-router).
- **Units go back to the cloud after a restart of the app:** they know a second DNS server. Use NAT or block their internet access.
- **A unit has no entities:** look for `MQTT` in the log.
- **A unit cannot leave its native zone, "the house number is not known yet":** no broadcast has arrived. The units and Home Assistant must be in the same subnet.
- **"… measures % and is not used as temperature":** the wrong sensor is in this field.
- **"… does not take over …":** the unit has not confirmed a command after several attempts. Check its Wi-Fi signal.
- **`Unknown bytes` in the log:** the firmware uses an unknown format. Please open an issue with these lines.
