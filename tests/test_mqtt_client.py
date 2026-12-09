"""MQTT callbacks tested with a fake client: no broker or Arduino needed."""

from types import SimpleNamespace
from unittest.mock import MagicMock

from config import TOPICS
from mqtt_client import SensorSubscriber
from sensors import SensorStore


def make_subscriber():
    store = SensorStore()
    client = MagicMock()
    subscriber = SensorSubscriber(store, host="broker.test", port=1883,
                                  client=client)
    return subscriber, store, client


def success():
    return SimpleNamespace(is_failure=False)


def test_start_connects_in_background_without_blocking():
    subscriber, _, client = make_subscriber()
    subscriber.start()
    client.connect_async.assert_called_once()
    assert client.connect_async.call_args.args[:2] == ("broker.test", 1883)
    client.loop_start.assert_called_once()
    client.reconnect_delay_set.assert_called_once()
    assert subscriber.status.as_dict()["state"] == "connecting"


def test_on_connect_subscribes_to_all_five_topics():
    subscriber, _, client = make_subscriber()
    subscriber.on_connect(client, None, {}, success(), None)
    subscribed = [topic for topic, _ in client.subscribe.call_args.args[0]]
    assert subscribed == TOPICS
    assert len(subscribed) == 5
    status = subscriber.status.as_dict()
    assert status["connected"] is True
    assert status["state"] == "connected"


def test_refused_connection_is_reported():
    subscriber, _, client = make_subscriber()
    refused = SimpleNamespace(is_failure=True)
    subscriber.on_connect(client, None, {}, refused, None)
    client.subscribe.assert_not_called()
    assert subscriber.status.as_dict()["connected"] is False


def test_disconnect_and_reconnect_are_tracked():
    subscriber, _, client = make_subscriber()
    subscriber.on_connect(client, None, {}, success(), None)
    subscriber.on_disconnect(client, None, {}, 7, None)
    status = subscriber.status.as_dict()
    assert status["connected"] is False
    assert status["state"] == "reconnecting"

    subscriber.on_connect(client, None, {}, success(), None)
    status = subscriber.status.as_dict()
    assert status["connected"] is True
    assert status["reconnects"] == 1
    # Subscriptions are restored after reconnecting.
    assert client.subscribe.call_count == 2


def test_unreachable_broker_is_reported():
    subscriber, _, client = make_subscriber()
    subscriber.start()
    subscriber.on_connect_fail(client, None)
    status = subscriber.status.as_dict()
    assert status["connected"] is False
    assert status["state"] == "broker unreachable"
    assert "broker.test" in status["error"]


def test_failed_first_connection_reported_via_disconnect():
    # paho 2.x reports a failed TCP connection through on_disconnect.
    subscriber, _, client = make_subscriber()
    subscriber.start()
    subscriber.on_disconnect(client, None, {}, "Unspecified error", None)
    status = subscriber.status.as_dict()
    assert status["state"] == "broker unreachable"
    assert status["reconnects"] == 0


def test_on_message_stores_valid_reading():
    subscriber, store, client = make_subscriber()
    message = SimpleNamespace(topic="arduino/thermo",
                              payload=b'{"temperature": 24.0}')
    subscriber.on_message(client, None, message)
    assert store.get("arduino/thermo")["values"] == {"temperature": 24.0}


def test_on_message_survives_malformed_and_unknown_messages():
    subscriber, store, client = make_subscriber()
    subscriber.on_message(client, None,
                          SimpleNamespace(topic="arduino/knob", payload=b"{x"))
    subscriber.on_message(client, None,
                          SimpleNamespace(topic="other/topic", payload=b"1"))
    stats = store.snapshot()["stats"]
    assert stats["invalid_messages"] == 1
    assert stats["unsupported_messages"] == 1


def test_on_message_survives_unexpected_errors():
    subscriber, store, client = make_subscriber()
    store.process_message = MagicMock(side_effect=RuntimeError("boom"))
    subscriber.on_message(client, None,
                          SimpleNamespace(topic="arduino/knob", payload=b"1"))
