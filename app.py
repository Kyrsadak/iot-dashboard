"""Flask web dashboard for the Arduino UNO R4 WiFi MQTT sensors.

Run locally:   python app.py
Run in Docker: gunicorn (see Dockerfile), MQTT_ENABLED=1
"""

import logging

from flask import Flask, jsonify, render_template

import config
from sensors import SensorStore, UnsupportedTopic, now_iso, topic_name


def create_app(store=None, subscriber=None, start_mqtt=False):
    """Application factory.

    Tests call create_app() without MQTT, so they never need the broker
    or the Arduino. Production passes start_mqtt=True.
    """
    app = Flask(__name__)
    store = store or SensorStore()

    if subscriber is None and start_mqtt:
        from mqtt_client import SensorSubscriber

        subscriber = SensorSubscriber(store)
        subscriber.start()

    app.config["STORE"] = store
    app.config["SUBSCRIBER"] = subscriber

    def mqtt_status():
        if subscriber is None:
            return {
                "broker": "{}:{}".format(config.MQTT_HOST, config.MQTT_PORT),
                "connected": False,
                "state": "disabled",
            }
        return subscriber.status.as_dict()

    @app.get("/")
    def index():
        return render_template(
            "index.html",
            topics=[topic_name(topic) for topic in store.topics],
        )

    @app.get("/api/data")
    def api_data():
        data = store.snapshot()
        data["mqtt"] = mqtt_status()
        data["server_time"] = now_iso()
        return jsonify(data)

    @app.get("/api/status")
    def api_status():
        return jsonify(mqtt_status())

    @app.get("/api/sensors/<name>")
    def api_sensor(name):
        topic = "arduino/" + name
        try:
            reading = store.get(topic)
            history = store.history(topic)
        except UnsupportedTopic:
            return jsonify({"error": "unknown sensor: " + name}), 404
        return jsonify({"name": name, "latest": reading, "history": history})

    @app.get("/health")
    def health():
        # The web app is healthy even if the broker or Arduino is offline.
        return jsonify({"status": "ok", "mqtt": mqtt_status()["state"]})

    @app.errorhandler(404)
    def not_found(error):
        return jsonify({"error": "not found"}), 404

    return app


logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)

# Module-level app used by gunicorn ("app:app") and by the agent smoke test.
# MQTT starts only when MQTT_ENABLED=1, so importing this module is safe.
app = create_app(start_mqtt=config.MQTT_ENABLED)


if __name__ == "__main__":
    if not config.MQTT_ENABLED:
        app = create_app(start_mqtt=True)
    app.run(host=config.HTTP_HOST, port=config.HTTP_PORT, threaded=True)
