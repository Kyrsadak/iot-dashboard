"""Shared configuration of the IoT dashboard.

Every value can be overridden with an environment variable, so the same
code runs locally, inside Docker and inside the Jenkins pipeline.
"""

import os

MQTT_HOST = os.environ.get("MQTT_HOST", "192.168.232.253")
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_KEEPALIVE = int(os.environ.get("MQTT_KEEPALIVE", "30"))
MQTT_CLIENT_ID = os.environ.get("MQTT_CLIENT_ID", "")

# Set MQTT_ENABLED=1 to connect to the broker when the app module is imported
# (used by Docker / gunicorn). Tests leave it unset, so no network is touched.
MQTT_ENABLED = os.environ.get("MQTT_ENABLED", "0") == "1"

TOPICS = [
    "arduino/thermo",
    "arduino/distance",
    "arduino/knob",
    "arduino/movement",
    "arduino/buttons",
]

HTTP_HOST = os.environ.get("HTTP_HOST", "0.0.0.0")
HTTP_PORT = int(os.environ.get("HTTP_PORT", "5000"))

# How many past readings are kept per topic for the dashboard charts.
HISTORY_SIZE = int(os.environ.get("HISTORY_SIZE", "60"))

# Payloads larger than this are rejected as malformed.
MAX_PAYLOAD_BYTES = 2048
