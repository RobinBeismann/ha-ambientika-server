"""What the air of a zone has to do. Pure functions apart from Memory."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Any

from .zone_config import SPEEDS


@dataclass
class Memory:
    """Everything that needs hysteresis, one per zone."""

    flags: dict[Any, bool] = field(default_factory=dict)
    extract: list[str] | None = None
    since: datetime | None = None
    humid_since: datetime | None = None
    pause_until: datetime | None = None

    def toggle(self, name: Any, start: bool, stop: bool) -> bool:
        if start:
            self.flags[name] = True
        elif stop:
            self.flags[name] = False
        return self.flags.get(name, False)


@dataclass
class Outlook:
    """The next 24 hours: highest temperature and the water in the air of every hour."""

    temperature: float
    absolute: list[float]


@dataclass
class Decision:
    pattern: str  # off, manual, pendulum or flow
    reason: str
    extract: list[str] = field(default_factory=list)  # units that blow out (flow)
    speed: str = "wish"  # wish, low or boost


def _mean(values: list[float]) -> float | None:
    return sum(values) / len(values) if values else None


def decide(zone: dict, settings: dict, rooms: list[dict], memory: Memory, now: datetime, outlook: Outlook | None = None) -> Decision:
    def answer(pattern: str, reason: str, speed: str = "wish") -> Decision:
        memory.extract = None
        return Decision(pattern, reason, [], speed)

    if zone["program"] in ("off", "manual"):
        return answer(zone["program"], zone["program"])
    if zone["program"] == "pendulum":
        return answer("pendulum", "pendulum")

    # Fresh air comes in through the other rooms; a unit alone reverses and takes in its own.
    gains: dict[str, float | None] = {}
    for room in rooms:
        incoming = _mean([
            r["outdoor"]["absolute"] for r in rooms if (len(rooms) == 1 or r["serial"] != room["serial"]) and r["outdoor"]["absolute"] is not None
        ])
        gains[room["serial"]] = None if room["absolute"] is None or incoming is None else room["absolute"] - incoming

    # Rooms that need something. Every room is looked at every time, because the limits have some play.
    wet, humid, early, stale = [], [], [], []
    for room in rooms:
        serial, humidity, gain = room["serial"], room["humidity"], gains[room["serial"]]
        if humidity is None:
            memory.flags["humid", serial] = False
        elif memory.toggle(("humid", serial), humidity >= room["humidity_on"], humidity < room["humidity_off"]):
            wet.append(room)
            profit = 99 if gain is None else gain
            if memory.toggle(("useful", serial), profit >= 0.8, profit < 0.2):
                humid.append(room)
        # Nearly humid, while the outdoor air is dry now but will be too humid for hours of the next day.
        # The forecast only adds something. It never delays what a room needs now.
        possible = outlook is not None and gain is not None and humidity is not None
        muggy = sum(value > room["absolute"] - 0.8 for value in outlook.absolute) if possible else 0
        if memory.toggle(
            ("early", serial),
            possible and humidity >= room["humidity_on"] - 6 and gain >= 1.5 and muggy >= 6,
            not possible or humidity < room["humidity_off"] - 6 or gain < 0.5 or muggy < 3,
        ):
            early.append(room)
        air = room["air"]
        if memory.toggle(("air", serial), air is not None and air >= zone["air_limit"], air is None or air < zone["air_limit"] * 0.8):
            stale.append(room)

    inside = _mean([r["temperature"] for r in rooms if r["temperature"] is not None])
    outside = _mean([r["outdoor"]["temperature"] for r in rooms if r["outdoor"]["temperature"] is not None])
    known = inside is not None and outside is not None
    summer = settings["summer_temperature"]
    hot = memory.toggle(
        "hot", known and inside >= summer and outside >= inside + 1, not known or inside < summer - 1 or outside < inside
    )
    cooling = memory.toggle(
        "cooling",
        zone["cooling"] and known and inside >= summer + 1 and inside - 2 >= outside >= 12,
        not zone["cooling"] or not known or inside < summer or outside > inside - 1 or outside < 10,
    )
    # The night before a hot day: start 2 °C earlier, unless the night air is clearly more humid than the rooms.
    drier = _mean([gain for gain in gains.values() if gain is not None]) or 0
    possible = zone["cooling"] and known and outlook is not None
    precooling = memory.toggle(
        "precooling",
        possible and outlook.temperature >= summer + 2 and inside >= summer - 1 and inside - 2 >= outside >= 12 and drier >= -1,
        not possible or outlook.temperature < summer + 1 or inside < summer - 2 or outside > inside - 1 or outside < 10 or drier < -2,
    )

    # Warm air from outside only when a room really needs it, and then through the heat exchanger.
    if hot:
        if humid:
            return answer("pendulum", "humidity_hot", "boost")
        if stale:
            return answer("pendulum", "air_quality", "boost")
        return answer("off", "heat_protection")

    # One way flow: which units blow out?
    extract: list[str] | None = None
    reason = ""
    dry = humid or ([] if stale or cooling else early)
    speed = "boost" if humid else "wish"
    if not dry:
        memory.humid_since = None
    elif memory.humid_since is None:
        memory.humid_since = now
    elif now - memory.humid_since >= timedelta(minutes=120):
        # Something keeps the air humid. A pause also lets the sensors of the units see the other rooms again.
        memory.pause_until = now + timedelta(minutes=30)
        memory.humid_since = None
    if dry:
        if memory.pause_until is not None and now < memory.pause_until:
            memory.humid_since = None
            return answer("pendulum", "humidity_pause", speed)
        reason = "humidity" if humid else "predrying"
        if len(dry) < len(rooms) or len(rooms) == 1:
            extract = [room["serial"] for room in dry]
        else:
            # All rooms are humid: the driest one takes in the air. It only changes with a clear difference.
            driest = min(rooms, key=lambda room: room["humidity"])
            if memory.extract is not None:
                before = [room for room in rooms if room["serial"] not in memory.extract]
                if len(before) == 1 and before[0]["humidity"] - driest["humidity"] < 5:
                    driest = before[0]
            extract = [room["serial"] for room in rooms if room["serial"] != driest["serial"]]
    elif stale:
        return answer("pendulum", "air_quality", "boost")
    elif cooling or precooling:
        # Cool air into the warmest rooms, without the heat exchanger.
        reason = "cooling" if cooling else "precooling"
        order = sorted(rooms, key=lambda room: -99 if room["temperature"] is None else room["temperature"], reverse=True)
        extract = [room["serial"] for room in order[math.ceil(len(order) / 2) :]]
        if memory.extract is not None and len(memory.extract) == len(extract):
            extract = memory.extract
    if extract is not None:
        extract = sorted(extract)
        # A direction lasts at least 10 minutes, as long as one of the rooms it dries still needs it.
        if (
            memory.extract is not None
            and any(room["serial"] in memory.extract for room in dry)
            and now - memory.since < timedelta(minutes=10)
        ):
            extract = memory.extract
        # Do not cool down a cold room with air that skips the heat exchanger.
        coldest = min((r["temperature"] for r in rooms if r["serial"] not in extract and r["temperature"] is not None), default=None)
        limit = settings["min_temperature"]
        if memory.toggle("cold", coldest is not None and coldest < limit, coldest is None or coldest >= limit + 1):
            return answer("pendulum", "cold", speed)
        if memory.extract != extract:
            memory.since, memory.extract = now, extract
        return Decision("flow", reason, extract, speed)

    if wet:
        return answer("pendulum", "humid_outside", "low")
    lowest = min((room["humidity"] for room in rooms if room["humidity"] is not None), default=50)
    if memory.toggle("dry", lowest < 35, lowest >= 38):
        return answer("pendulum", "dry", "low")
    return answer("pendulum", "pendulum")


def unit_target(decision: Decision, zone: dict, unit: dict, index: int, period: str, half_cycle: float, now: datetime) -> tuple[str, str]:
    """Mode and speed of one unit at this moment."""
    speed = unit["speeds"][period]
    if decision.pattern == "off" or speed == "off":
        return "off", "low"
    if decision.speed == "low":
        speed = "low"
    # Louder than wanted only by day.
    elif decision.speed == "boost" and zone["boost"] and period == "day":
        speed = SPEEDS[min(2, SPEEDS.index(speed) + 1)]
    if decision.pattern == "flow":
        return ("extraction" if unit["serial"] in decision.extract else "intake"), speed
    # The rhythm follows the clock, so it stays the same after a restart and in all units.
    half = math.floor(now.timestamp() / half_cycle)
    return ("extraction" if (half + index) % 2 else "intake"), speed
