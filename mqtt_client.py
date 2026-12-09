"""MQTT subscriber that feeds a SensorStore.

paho-mqtt runs its network loop in a background thread (loop_start) and
reconnects automatically with an increasing delay, so a temporary broker
outage does not stop the web application.
"""

import logging
import threading

import paho.mqtt.client as mqtt

from config import (
    MQTT_CLIENT_ID,
    MQTT_HOST,
    MQTT_KEEPALIVE,
    MQTT_PORT,
    TOPICS,
)
from sensors import InvalidMessage, UnsupportedTopic, now_iso

log = logging.getLogger(__name__)


class MqttStatus:
    """Connection state shared between the MQTT thread and Flask."""

    def __init__(self, host, port):
        self._lock = threading.Lock()
        self._state = {
            "broker": "{}:{}".format(host, port),
            "connected": False,
            "state": "not started",
            "last_connected": None,
            "last_disconnected": None,
            "reconnects": 0,
            "error": None,
        }

    def update(self, **changes):
        with self._lock:
            self._state.update(changes)

    def increment_reconnects(self):
        with self._lock:
            self._state["reconnects"] += 1

    def as_dict(self):
        with self._lock:
            return dict(self._state)


class SensorSubscriber:
    """Connects to the broker, subscribes to TOPICS and stores readings."""

    def __init__(self, store, host=MQTT_HOST, port=MQTT_PORT,
                 topics=TOPICS, client=None):
        self.store = store
        self.host = host
        self.port = port
        self.topics = list(topics)
        self.status = MqttStatus(host, port)
        self._connected_once = False

        # A ready client can be injected by the tests (no network needed).
        self.client = client or mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id=MQTT_CLIENT_ID,
        )
        self.client.on_connect = self.on_connect
        self.client.on_disconnect = self.on_disconnect
        self.client.on_connect_fail = self.on_connect_fail
        self.client.on_message = self.on_message

    # --- lifecycle -------------------------------------------------------

    def start(self):
        """Start connecting in the background; never blocks or raises."""
        self.status.update(state="connecting")
        self.client.reconnect_delay_set(min_delay=1, max_delay=30)
        self.client.connect_async(self.host, self.port, MQTT_KEEPALIVE)
        self.client.loop_start()
        log.info("MQTT connecting to %s:%s", self.host, self.port)

    def stop(self):
        self.client.disconnect()
        self.client.loop_stop()
        self.status.update(connected=False, state="stopped")

    # --- paho callbacks (run in the MQTT network thread) -------------------

    def on_connect(self, client, userdata, flags, reason_code, properties=None):
        if getattr(reason_code, "is_failure", False):
            self.status.update(
                connected=False,
                state="connection refused",
                error=str(reason_code),
            )
            log.warning("MQTT connection refused: %s", reason_code)
            return

        if self._connected_once:
            self.status.increment_reconnects()
        self._connected_once = True

        # Subscribing in on_connect restores subscriptions after a reconnect.
        client.subscribe([(topic, 0) for topic in self.topics])
        self.status.update(
            connected=True,
            state="connected",
            last_connected=now_iso(),
            error=None,
        )
        log.info("MQTT connected, subscribed to %s", self.topics)

    def on_disconnect(self, client, userdata, flags, reason_code,
                      properties=None):
        # paho 2.x also calls on_disconnect when a connection attempt fails
        # (e.g. TCP timeout). If we were not connected, the broker is
        # unreachable rather than "reconnecting".
        if not self.status.as_dict()["connected"]:
            self.on_connect_fail(client, userdata)
            return
        self.status.update(
            connected=False,
            state="reconnecting",
            last_disconnected=now_iso(),
            error=None if reason_code == 0 else str(reason_code),
        )
        log.warning("MQTT disconnected (%s), reconnecting", reason_code)

    def on_connect_fail(self, client, userdata):
        # Called by paho when a (re)connection attempt cannot reach the broker;
        # paho keeps retrying in the background.
        self.status.update(
            connected=False,
            state="broker unreachable",
            error="cannot reach {}:{}, retrying".format(self.host, self.port),
        )
        log.warning("MQTT broker %s:%s unreachable, retrying",
                    self.host, self.port)

    def on_message(self, client, userdata, message):
        # Exceptions must not escape: they would kill paho's network thread.
        try:
            self.store.process_message(message.topic, message.payload)
        except (InvalidMessage, UnsupportedTopic) as error:
            log.warning("Ignored message on %s: %s", message.topic, error)
        except Exception:  # noqa: BLE001 - keep the MQTT thread alive
            log.exception("Unexpected error while processing a message")
