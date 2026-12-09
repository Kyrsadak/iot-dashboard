# IoT dashboard architecture

Arduino UNO R4 WiFi --MQTT (TCP 1883)--> broker 192.168.232.253
  --> paho-mqtt network thread (mqtt_client.SensorSubscriber.on_message)
  --> sensors.SensorStore.process_message (parse + store under a Lock)
  <-- Flask request threads read SensorStore.snapshot()
  <-- browser calls GET /api/data every second with fetch() and redraws cards.

## Topics
arduino/thermo, arduino/distance, arduino/knob, arduino/movement, arduino/buttons.
The dashboard name of a topic is the part after "arduino/".

## Payload parsing (sensors.parse_payload)
Accepted: JSON object, JSON scalar, plain number, key=value pairs separated
by ";" or ",", short plain text. ON/true -> True, OFF/false -> False.
Rejected (InvalidMessage): empty, not UTF-8, larger than 2048 bytes,
broken JSON, JSON array, empty object, null, NaN/Infinity, control characters.
Unknown topics raise UnsupportedTopic. Both are counted in stats.

## JSON API
GET /api/data -> {"sensors": {name: reading|null}, "history": {name: [...]},
  "stats": {"messages", "invalid_messages", "unsupported_messages",
  "last_error"}, "mqtt": {"broker", "connected", "state", ...},
  "server_time"}
reading = {"topic", "name", "values", "units", "raw", "received_at", "count"}
GET /api/status -> MQTT status. GET /api/sensors/<name> -> latest + history,
404 for unknown names. GET /health -> {"status": "ok"} even without MQTT.

## Reliability
connect_async + loop_start: the web server starts even if the broker is down.
reconnect_delay_set(1, 30): automatic reconnect with back-off.
Subscriptions happen in on_connect, so they are restored after reconnecting.
on_message catches every exception so the MQTT thread never dies.

## Testing
pytest, Flask test_client, unittest.mock.MagicMock as fake MQTT client.
create_app(start_mqtt=False) is the default, so tests never touch the network.
