"""Weather app backend.

One image, three roles:
  uvicorn main:app          -> read-only HTTP API
  python main.py collect    -> fetch current weather and store it (CronJob)
  python main.py migrate    -> create table and database users (Job)
"""
import json
import os
import sys
import threading
import time
import urllib.request

import boto3
import psycopg
from fastapi import FastAPI, HTTPException, Query

# Fixed list on purpose: users never control what we request from the internet.
CITIES = {
    "Tel Aviv": (32.08, 34.78),
    "London": (51.51, -0.13),
    "New York": (40.71, -74.01),
    "Tokyo": (35.68, 139.69),
    "Sydney": (-33.87, 151.21),
}

SCHEMA = """
CREATE TABLE IF NOT EXISTS weather (
    city          text        NOT NULL,
    observed_at   timestamptz NOT NULL,
    temperature_c real        NOT NULL,
    humidity_pct  real        NOT NULL,
    wind_kmh      real        NOT NULL,
    PRIMARY KEY (city, observed_at)
);
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'weather_ro') THEN CREATE ROLE weather_ro LOGIN; END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'weather_rw') THEN CREATE ROLE weather_rw LOGIN; END IF;
    -- rds_iam exists only on RDS: it turns on token login for these users
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'rds_iam') THEN GRANT rds_iam TO weather_ro, weather_rw; END IF;
END $$;
GRANT SELECT ON weather TO weather_ro;
GRANT SELECT, INSERT ON weather TO weather_rw;
"""

def connect(user=None, password=None):
    host = os.environ["DB_HOST"]
    user = user or os.environ["DB_USER"]
    if password is None:
        # Short-lived IAM token instead of a stored password
        password = boto3.client("rds").generate_db_auth_token(DBHostname=host, Port=5432, DBUsername=user)
    return psycopg.connect(
        host=host,
        dbname=os.environ.get("DB_NAME", "weather"),
        user=user,
        password=password,
        sslmode=os.environ.get("DB_SSLMODE", "verify-full"),
        sslrootcert=os.environ.get("DB_CA", "/app/rds-ca.pem"),
        connect_timeout=5,
    )


def query(sql, params=()):
    with connect() as conn:
        cur = conn.execute(sql, params)
        names = [c.name for c in cur.description]
        return [dict(zip(names, row)) for row in cur.fetchall()]


# Data changes every 15 minutes, so each pod reuses an answer for CACHE_SECONDS.
# The lock allows one database read at a time per pod: traffic cannot exhaust the connections.
CACHE_SECONDS = 60
cache, cache_lock = {}, threading.Lock()


def cached_query(sql, params=()):
    with cache_lock:
        expires, rows = cache.get((sql, params), (0, None))
        if time.monotonic() >= expires:
            rows = query(sql, params)
            cache[(sql, params)] = (time.monotonic() + CACHE_SECONDS, rows)
        return rows


app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


@app.get("/healthz")
def healthz():
    """Liveness: the process is up. Does not touch the database on purpose."""
    return {"status": "ok"}


@app.get("/api/ready")
def ready():
    """Readiness: we can reach the database and the table exists."""
    query("SELECT 1 FROM weather LIMIT 1")
    return {"status": "ready"}


@app.get("/api/weather")
def current():
    """Latest reading for every city."""
    return cached_query(
        "SELECT DISTINCT ON (city) city, observed_at, temperature_c, humidity_pct, wind_kmh "
        "FROM weather ORDER BY city, observed_at DESC"
    )


@app.get("/api/history")
def history(city: str, hours: int = Query(24, ge=1, le=720)):
    if city not in CITIES:
        raise HTTPException(404, "unknown city")
    return cached_query(
        "SELECT city, observed_at, temperature_c, humidity_pct, wind_kmh "
        "FROM weather WHERE city = %s "
        "AND observed_at > now() - make_interval(hours => %s) ORDER BY observed_at DESC",
        (city, hours),
    )


def fetch_readings():
    lats = ",".join(str(lat) for lat, _ in CITIES.values())
    lons = ",".join(str(lon) for _, lon in CITIES.values())
    url = (
        "https://api.open-meteo.com/v1/forecast"
        f"?latitude={lats}&longitude={lons}"
        "&current=temperature_2m,relative_humidity_2m,wind_speed_10m"
    )
    with urllib.request.urlopen(url, timeout=10) as response:  # nosec B310 - fixed https URL
        return parse_readings(json.load(response))


def parse_readings(payload):
    """Open-Meteo returns one object per location, in the order we asked."""
    if len(payload) != len(CITIES):
        raise ValueError("unexpected number of locations in response")
    return [
        (
            city,
            item["current"]["time"] + "+00:00",  # API times are UTC
            item["current"]["temperature_2m"],
            item["current"]["relative_humidity_2m"],
            item["current"]["wind_speed_10m"],
        )
        for city, item in zip(CITIES, payload)
    ]


def collect():
    rows = fetch_readings()
    with connect() as conn:
        conn.cursor().executemany(
            "INSERT INTO weather (city, observed_at, temperature_c, humidity_pct, wind_kmh) "
            "VALUES (%s, %s, %s, %s, %s) ON CONFLICT DO NOTHING",
            rows,
        )
    print(f"COLLECT_OK cities={len(rows)}", flush=True)  # CloudWatch alarm watches this line


def migrate():
    """Runs with the database admin password, read from Secrets Manager."""
    secret = boto3.client("secretsmanager").get_secret_value(SecretId=os.environ["DB_SECRET_ARN"])
    admin = json.loads(secret["SecretString"])
    with connect(admin["username"], admin["password"]) as conn:
        conn.execute(SCHEMA)
    print("MIGRATE_OK", flush=True)


if __name__ == "__main__":
    {"collect": collect, "migrate": migrate}[sys.argv[1]]()
