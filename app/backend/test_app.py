import pytest
from fastapi.testclient import TestClient

import main

client = TestClient(main.app)


def test_health():
    assert client.get("/healthz").status_code == 200


def test_unknown_city_is_rejected_before_the_database():
    assert client.get("/api/history", params={"city": "x' OR 1=1 --"}).status_code == 404


def test_hours_is_bounded():
    assert client.get("/api/history", params={"city": "London", "hours": 100000}).status_code == 422


def test_history_uses_parameters(monkeypatch):
    seen = {}
    main.cache.clear()
    monkeypatch.setattr(main, "query", lambda sql, params=(): seen.update(sql=sql, params=params) or [])
    assert client.get("/api/history", params={"city": "London"}).json() == []
    assert seen["params"] == ("London", 24)
    assert "London" not in seen["sql"]


def test_repeated_requests_hit_the_database_once(monkeypatch):
    calls = []
    main.cache.clear()
    monkeypatch.setattr(main, "query", lambda sql, params=(): calls.append(sql) or [])
    for _ in range(20):
        client.get("/api/weather")
    assert len(calls) == 1


def test_parse_readings():
    item = {"current": {"time": "2026-01-01T10:00", "temperature_2m": 1.5,
                        "relative_humidity_2m": 80, "wind_speed_10m": 3}}
    rows = main.parse_readings([item] * len(main.CITIES))
    assert rows[0] == ("Tel Aviv", "2026-01-01T10:00+00:00", 1.5, 80, 3)


def test_parse_readings_rejects_partial_response():
    with pytest.raises(ValueError):
        main.parse_readings([])
