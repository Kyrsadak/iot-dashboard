"""Flask availability and JSON API responses (MQTT disabled)."""

from types import SimpleNamespace

import pytest

from app import create_app
from sensors import SensorStore


@pytest.fixture
def store():
    return SensorStore()


@pytest.fixture
def client(store):
    app = create_app(store=store)
    app.config["TESTING"] = True
    return app.test_client()


def test_dashboard_page_is_available(client):
    response = client.get("/")
    assert response.status_code == 200
    html = response.get_data(as_text=True)
    for name in ("thermo", "distance", "knob", "movement", "buttons"):
        assert "card-" + name in html


def test_health_endpoint(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.get_json()["status"] == "ok"


def test_api_data_without_sensor_data(client):
    response = client.get("/api/data")
    assert response.status_code == 200
    assert response.is_json
    data = response.get_json()
    assert set(data["sensors"]) == {
        "thermo", "distance", "knob", "movement", "buttons"
    }
    assert all(value is None for value in data["sensors"].values())
    assert data["mqtt"]["connected"] is False
    assert data["mqtt"]["state"] == "disabled"
    assert data["stats"]["messages"] == 0
    assert "server_time" in data


def test_api_data_returns_stored_readings(client, store):
    store.process_message("arduino/thermo", b'{"temperature": 25.5}')
    store.process_message("arduino/distance", b"42")
    data = client.get("/api/data").get_json()
    assert data["sensors"]["thermo"]["values"] == {"temperature": 25.5}
    assert data["sensors"]["distance"]["values"] == {"value": 42}
    assert data["sensors"]["knob"] is None
    assert data["stats"]["messages"] == 2
    assert len(data["history"]["thermo"]) == 1


def test_api_reports_invalid_messages(client, store):
    with pytest.raises(ValueError):
        store.process_message("arduino/knob", b"{bad")
    data = client.get("/api/data").get_json()
    assert data["stats"]["invalid_messages"] == 1
    assert data["sensors"]["knob"] is None


def test_api_single_sensor(client, store):
    store.process_message("arduino/knob", b"700")
    response = client.get("/api/sensors/knob")
    assert response.status_code == 200
    data = response.get_json()
    assert data["latest"]["values"] == {"value": 700}
    assert len(data["history"]) == 1


def test_api_unknown_sensor_returns_404_json(client):
    response = client.get("/api/sensors/unknown")
    assert response.status_code == 404
    assert "error" in response.get_json()


def test_unknown_route_returns_404_json(client):
    response = client.get("/no/such/page")
    assert response.status_code == 404
    assert response.is_json


def test_status_endpoint_uses_subscriber_status(store):
    fake_status = SimpleNamespace(as_dict=lambda: {
        "broker": "broker.test:1883", "connected": True, "state": "connected"
    })
    app = create_app(store=store,
                     subscriber=SimpleNamespace(status=fake_status))
    data = app.test_client().get("/api/status").get_json()
    assert data["connected"] is True
    assert data["state"] == "connected"


def test_module_level_app_does_not_need_broker():
    from app import app
    assert app.test_client().get("/health").status_code == 200
