"""Parsing and thread-safe storage of MQTT sensor messages.

The MQTT network thread writes into SensorStore while Flask request
threads read from it, so every access goes through one lock.
"""

import json
import math
import threading
from collections import deque
from datetime import datetime, timezone

from config import HISTORY_SIZE, MAX_PAYLOAD_BYTES, TOPICS


class InvalidMessage(ValueError):
    """Raised when an MQTT payload cannot be interpreted."""


class UnsupportedTopic(ValueError):
    """Raised when a message arrives on a topic the dashboard does not know."""


# Best-effort units, guessed from field names. Adjust after Task 1
# (see docs/mqtt_payloads.md) if the Arduino sketch uses other names.
UNITS = {
    "temperature": "°C",
    "temp": "°C",
    "celsius": "°C",
    "humidity": "%",
    "hum": "%",
    "distance": "cm",
    "cm": "cm",
    "mm": "mm",
    "knob": "",
    "percent": "%",
    "voltage": "V",
}


def now_iso():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def topic_name(topic):
    """'arduino/thermo' -> 'thermo'."""
    return topic.rsplit("/", 1)[-1]


def _clean_value(value):
    """Reject NaN/Infinity, which are not valid in the JSON API."""
    if isinstance(value, float) and not math.isfinite(value):
        raise InvalidMessage("non-finite number")
    return value


def _number_or_text(text):
    """'23.5' -> 23.5, '7' -> 7, 'true' -> True, other text stays text."""
    lowered = text.lower()
    if lowered in ("true", "on"):
        return True
    if lowered in ("false", "off"):
        return False
    try:
        return int(text)
    except ValueError:
        pass
    try:
        return _clean_value(float(text))
    except ValueError:
        return text


def parse_payload(payload):
    """Convert a raw MQTT payload into a flat dict of sensor values.

    Accepted formats:
      * JSON object            {"temperature": 23.5, "humidity": 41}
      * JSON scalar            23.5 / true / "MOTION"
      * plain text number      23.5
      * key=value pairs        temperature=23.5;humidity=41  (',' or ';')
      * plain text             MOTION
    Anything else raises InvalidMessage.
    """
    if isinstance(payload, (bytes, bytearray)):
        if len(payload) > MAX_PAYLOAD_BYTES:
            raise InvalidMessage("payload too large")
        try:
            text = bytes(payload).decode("utf-8")
        except UnicodeDecodeError as error:
            raise InvalidMessage("payload is not UTF-8") from error
    elif isinstance(payload, str):
        text = payload
    else:
        raise InvalidMessage("unsupported payload type")

    text = text.strip()
    if not text:
        raise InvalidMessage("empty payload")
    if len(text) > MAX_PAYLOAD_BYTES:
        raise InvalidMessage("payload too large")

    if text[0] in "{[\"" or text in ("true", "false", "null"):
        try:
            data = json.loads(text)
        except json.JSONDecodeError as error:
            raise InvalidMessage("invalid JSON: " + error.msg) from error
        return _from_json(data)

    if "=" in text:
        return _from_pairs(text)

    if not text.isprintable():
        raise InvalidMessage("payload contains control characters")

    return {"value": _number_or_text(text)}


def _from_json(data):
    if isinstance(data, dict):
        if not data:
            raise InvalidMessage("empty JSON object")
        values = {}
        for key, value in data.items():
            if isinstance(value, (dict, list)):
                # Nested values are kept as compact JSON text.
                values[str(key)] = json.dumps(value)
            elif value is None or isinstance(value, (bool, int, float, str)):
                values[str(key)] = _clean_value(value)
        return values
    if isinstance(data, list):
        raise InvalidMessage("JSON arrays are not supported")
    if data is None:
        raise InvalidMessage("null payload")
    return {"value": _clean_value(data)}


def _from_pairs(text):
    values = {}
    for part in text.replace(";", ",").split(","):
        part = part.strip()
        if not part:
            continue
        if "=" not in part:
            raise InvalidMessage("expected key=value, got: " + part)
        key, value = (item.strip() for item in part.split("=", 1))
        if not key:
            raise InvalidMessage("empty key")
        values[key] = _number_or_text(value)
    if not values:
        raise InvalidMessage("no key=value pairs")
    return values


def units_for(values, topic=""):
    """Unit per field; a bare "value" falls back to the topic name."""
    units = {}
    for key in values:
        name = key.lower()
        if name == "value":
            name = topic_name(topic).lower()
        units[key] = UNITS.get(name, "")
    return units


class SensorStore:
    """Latest reading, short history and statistics for every topic."""

    def __init__(self, topics=TOPICS, history_size=HISTORY_SIZE):
        self._lock = threading.Lock()
        self._topics = list(topics)
        self._latest = {topic: None for topic in self._topics}
        self._history = {
            topic: deque(maxlen=history_size) for topic in self._topics
        }
        self._counts = {topic: 0 for topic in self._topics}
        self.invalid_messages = 0
        self.unsupported_messages = 0
        self.last_error = None

    @property
    def topics(self):
        return list(self._topics)

    def process_message(self, topic, payload):
        """Parse and store one MQTT message.

        Returns the stored reading. Raises UnsupportedTopic or InvalidMessage;
        the counters are updated before raising so the dashboard can show them.
        """
        if topic not in self._latest:
            with self._lock:
                self.unsupported_messages += 1
                self.last_error = "unsupported topic: " + str(topic)
            raise UnsupportedTopic(topic)

        try:
            values = parse_payload(payload)
        except InvalidMessage as error:
            with self._lock:
                self.invalid_messages += 1
                self.last_error = "{}: {}".format(topic, error)
            raise

        if isinstance(payload, (bytes, bytearray)):
            raw = bytes(payload).decode("utf-8")
        else:
            raw = payload
        reading = {
            "topic": topic,
            "name": topic_name(topic),
            "values": values,
            "units": units_for(values, topic),
            "raw": raw.strip(),
            "received_at": now_iso(),
        }

        with self._lock:
            self._counts[topic] += 1
            reading["count"] = self._counts[topic]
            self._latest[topic] = reading
            self._history[topic].append(
                {"t": reading["received_at"], "values": values}
            )

        return dict(reading)

    def get(self, topic):
        """Latest reading of one topic (a copy) or None."""
        if topic not in self._latest:
            raise UnsupportedTopic(topic)
        with self._lock:
            reading = self._latest[topic]
            return None if reading is None else dict(reading)

    def history(self, topic):
        if topic not in self._history:
            raise UnsupportedTopic(topic)
        with self._lock:
            return list(self._history[topic])

    def snapshot(self):
        """All topics at once, safe to serialise as JSON."""
        with self._lock:
            return {
                "sensors": {
                    topic_name(topic): (
                        None if reading is None else dict(reading)
                    )
                    for topic, reading in self._latest.items()
                },
                "history": {
                    topic_name(topic): list(items)
                    for topic, items in self._history.items()
                },
                "stats": {
                    "messages": sum(self._counts.values()),
                    "invalid_messages": self.invalid_messages,
                    "unsupported_messages": self.unsupported_messages,
                    "last_error": self.last_error,
                },
            }
