"""Everything the app says in Home Assistant, in German and English."""

TEXTS = {
    "de": {
        "starting": "Startet",
        "manual": "Lüfter werden einzeln bedient",
        "off": "Ausgeschaltet",
        "pendulum": "Pendelt mit Wärmerückgewinnung",
        "humidity": "Entfeuchtet, Abluft: {0}",
        "humidity_hot": "Entfeuchtet pendelnd, weil es draußen wärmer ist",
        "humidity_pause": "Pendelt 30 min nach langem Entfeuchten",
        "humid_outside": "Zu feucht, aber draußen ist die Luft noch feuchter",
        "air_quality": "Lüftet stärker wegen schlechter Luft",
        "heat_protection": "Pausiert, weil es draußen wärmer ist",
        "cooling": "Kühlt mit Außenluft",
        "dry": "Lüftet schwach, weil die Luft trocken ist",
        "cold": "Pendelt, weil ein Raum zu kalt für direkte Außenluft ist",
        "predrying": "Trocknet vor, weil es draußen feuchter wird, Abluft: {0}",
        "precooling": "Kühlt vor, weil es heiß wird",
        "wish_off": "Aus, wie für diese Zeit gewünscht",
        "now": "jetzt: {0}",
        "period_day": "Tag", "period_twilight": "Dämmerung", "period_dark": "Nacht", "period_quiet": "Anwesenheit",
    },
    "en": {
        "starting": "Starting",
        "manual": "Units are controlled one by one",
        "off": "Switched off",
        "pendulum": "Reversing with heat recovery",
        "humidity": "Drying, extraction: {0}",
        "humidity_hot": "Drying while reversing, because it is warmer outside",
        "humidity_pause": "Reversing for 30 min after drying for long",
        "humid_outside": "Too humid, but the outdoor air is even more humid",
        "air_quality": "More air because of bad air quality",
        "heat_protection": "Paused, because it is warmer outside",
        "cooling": "Cooling with outdoor air",
        "dry": "Low speed, because the air is dry",
        "cold": "Reversing, because a room is too cold for direct outdoor air",
        "predrying": "Drying early, because the outdoor air gets more humid, extraction: {0}",
        "precooling": "Cooling early, because it gets hot",
        "wish_off": "Off, as wanted for this time",
        "now": "now: {0}",
        "period_day": "Day", "period_twilight": "Twilight", "period_dark": "Night", "period_quiet": "Presence",
    },
}
# Values of the sensor "Current operation".
REASONS = (
    "starting", "manual", "off", "pendulum", "humidity", "humidity_hot", "humidity_pause", "humid_outside", "air_quality",
    "heat_protection", "cooling", "dry", "cold", "predrying", "precooling",
)
