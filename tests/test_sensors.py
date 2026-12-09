"""Payload processing, storage/retrieval, invalid messages, unknown topics."""

import json
import threading

import pytest

from sensors import (
    InvalidMessage,
    SensorStore,
    UnsupportedTopic,
    parse_payload,
)


# --- payload processing ---------------------------------------------------

def test_parse_json_object():
    assert parse_payload(b'{"temperature": 23.5, "humidity": 41}') == {
        "temperature": 23.5,
        "humidity": 41,
    }


def test_parse_plain_number():
    assert parse_payload(b"123") == {"value": 123}
    assert parse_payload(b" 18.75 \n") == {"value": 18.75}


def test_parse_json_scalars():
    assert parse_payload(b"true") == {"value": True}
    assert parse_payload(b'"MOTION"') == {"value": "MOTION"}


def test_parse_key_value_pairs():
    assert parse_payload(b"b1=1;b2=0") == {"b1": 1, "b2": 0}
    assert parse_payload("temp=21.5, hum=40") == {"temp": 21.5, "hum": 40}


def test_parse_plain_text_and_switch_words():
    assert parse_payload(b"DETECTED") == {"value": "DETECTED"}
    assert parse_payload(b"ON") == {"value": True}
    assert parse_payload(b"off") == {"value": False}


def test_parse_nested_json_is_kept_as_text():
    values = parse_payload(b'{"buttons": [1, 0]}')
    assert json.loads(values["buttons"]) == [1, 0]


# --- invalid messages -----------------------------------------------------

@pytest.mark.parametrize(
    "payload",
    [
        b"",
        b"   ",
        b"{not json",
        b'{"temperature": }',
        b"[1, 2, 3]",
        b"{}",
        b"null",
        b"\xff\xfe\x00",
        b"x" * 5000,
        b"a=1;broken",
        b"=5",
        b'{"t": NaN}',
        b'{"t": Infinity}',
        b"\x01\x02",
    ],
)
def test_invalid_payloads_raise(payload):
    with pytest.raises(InvalidMessage):
        parse_payload(payload)


def test_unsupported_payload_type():
    with pytest.raises(InvalidMessage):
        parse_payload(12345)


def test_invalid_message_is_counted_and_not_stored():
    store = SensorStore()
    with pytest.raises(InvalidMessage):
        store.process_message("arduino/thermo", b"{broken")
    assert store.get("arduino/thermo") is None
    stats = store.snapshot()["stats"]
    assert stats["invalid_messages"] == 1
    assert "arduino/thermo" in stats["last_error"]


def test_invalid_message_keeps_previous_value():
    store = SensorStore()
    store.process_message("arduino/knob", b"512")
    with pytest.raises(InvalidMessage):
        store.process_message("arduino/knob", b"\xff")
    assert store.get("arduino/knob")["values"] == {"value": 512}


# --- unsupported topics ---------------------------------------------------

def test_unsupported_topic_is_rejected_and_counted():
    store = SensorStore()
    with pytest.raises(UnsupportedTopic):
        store.process_message("arduino/unknown", b"1")
    snapshot = store.snapshot()
    assert "unknown" not in snapshot["sensors"]
    assert snapshot["stats"]["unsupported_messages"] == 1


def test_get_unknown_topic_raises():
    store = SensorStore()
    with pytest.raises(UnsupportedTopic):
        store.get("home/kitchen")
    with pytest.raises(UnsupportedTopic):
        store.history("home/kitchen")


# --- storage and retrieval ------------------------------------------------

def test_empty_store_has_all_topics_without_data():
    snapshot = SensorStore().snapshot()
    assert set(snapshot["sensors"]) == {
        "thermo", "distance", "knob", "movement", "buttons"
    }
    assert all(value is None for value in snapshot["sensors"].values())
    assert snapshot["stats"]["messages"] == 0


def test_store_and_retrieve_latest_reading():
    store = SensorStore()
    store.process_message("arduino/thermo", b'{"temperature": 22.1}')
    store.process_message("arduino/thermo", b'{"temperature": 22.4}')
    reading = store.get("arduino/thermo")
    assert reading["values"] == {"temperature": 22.4}
    assert reading["units"] == {"temperature": "°C"}
    assert reading["name"] == "thermo"
    assert reading["count"] == 2
    assert reading["received_at"]


def test_plain_value_unit_comes_from_topic():
    store = SensorStore()
    store.process_message("arduino/distance", b"42")
    assert store.get("arduino/distance")["units"] == {"value": "cm"}


def test_history_is_limited():
    store = SensorStore(history_size=3)
    for value in range(5):
        store.process_message("arduino/distance", str(value).encode())
    history = store.history("arduino/distance")
    assert [item["values"]["value"] for item in history] == [2, 3, 4]


def test_returned_reading_is_a_copy():
    store = SensorStore()
    store.process_message("arduino/knob", b"10")
    store.get("arduino/knob")["count"] = 999
    assert store.get("arduino/knob")["count"] == 1


def test_snapshot_is_json_serialisable():
    store = SensorStore()
    store.process_message("arduino/movement", b"1")
    store.process_message("arduino/buttons", bytearray(b"b1=1;b2=0"))
    json.dumps(store.snapshot())


def test_concurrent_writes_are_not_lost():
    store = SensorStore()

    def writer():
        for _ in range(200):
            store.process_message("arduino/knob", b"1")

    threads = [threading.Thread(target=writer) for _ in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    assert store.get("arduino/knob")["count"] == 1600
    assert store.snapshot()["stats"]["messages"] == 1600
