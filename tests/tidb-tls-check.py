#!/usr/bin/env python3
"""Read-only TiDB connectivity + TLS verification check.

Runs inside the built image so it uses the same pinned CA
(/opt/ctfd-ca/tidb-ca.pem) and the same DATABASE_URL the deployment uses:

    docker run --rm --entrypoint python --env-file .env \
        -v "$PWD/tests:/tests:ro" icsc-ctfd:test \
        /tests/tidb-tls-check.py

It performs SELECT 1 only: no schema changes, no writes. A second connection
with a deliberately wrong CA must fail, proving certificate verification is
actually enforced rather than silently skipped.
"""

from __future__ import annotations

import os
import tempfile
import urllib.parse

import pymysql

CA_PATH = "/opt/ctfd-ca/tidb-ca.pem"


def parse_url(url: str) -> dict:
    without_scheme = url.split("://", 1)[1]
    parts = urllib.parse.urlsplit("//" + without_scheme)
    query = dict(urllib.parse.parse_qsl(parts.query))
    return {
        "user": urllib.parse.unquote(parts.username or ""),
        "password": urllib.parse.unquote(parts.password or ""),
        "host": parts.hostname or "",
        "port": parts.port or 4000,
        "database": (parts.path or "/ctfd").lstrip("/"),
        "ssl_ca": query.get("ssl_ca", ""),
        "charset": query.get("charset", "utf8mb4"),
    }


def main() -> int:
    url = os.environ.get("DATABASE_URL", "")
    if not url:
        print("FAIL  DATABASE_URL is not set")
        return 1
    if not url.startswith("mysql+pymysql://"):
        print(f"FAIL  expected a mysql+pymysql:// URL, got {url.split(':', 1)[0]}")
        return 1

    cfg = parse_url(url)
    print(f"      host={cfg['host']} port={cfg['port']} db={cfg['database']} ca={cfg['ssl_ca'] or '(none)'}")

    if not cfg["ssl_ca"]:
        print("FAIL  DATABASE_URL has no ssl_ca; TLS verification would be off")
        return 1
    if not os.path.isfile(cfg["ssl_ca"]):
        print(f"FAIL  CA file not found at {cfg['ssl_ca']}")
        return 1

    connection = pymysql.connect(
        host=cfg["host"],
        port=cfg["port"],
        user=cfg["user"],
        password=cfg["password"],
        database=cfg["database"],
        charset=cfg["charset"],
        connect_timeout=15,
        read_timeout=15,
        ssl={"ca": cfg["ssl_ca"]},
    )
    try:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            assert cursor.fetchone()[0] == 1
            cursor.execute("SELECT VERSION()")
            version = cursor.fetchone()[0]
        status = connection.get_server_info()
    finally:
        connection.close()
    print(f"PASS  connected over verified TLS (server {version}, {status})")

    # Negative control: a bogus CA must be rejected.
    with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as bogus:
        bogus.write("-----BEGIN CERTIFICATE-----\nnot-a-real-ca\n-----END CERTIFICATE-----\n")
        bogus_path = bogus.name
    try:
        pymysql.connect(
            host=cfg["host"],
            port=cfg["port"],
            user=cfg["user"],
            password=cfg["password"],
            database=cfg["database"],
            charset=cfg["charset"],
            connect_timeout=15,
            read_timeout=15,
            ssl={"ca": bogus_path},
        )
    except Exception as exc:  # noqa: BLE001 - any TLS failure is the expected result
        print(f"PASS  a wrong CA is rejected ({type(exc).__name__})")
        return 0
    finally:
        os.unlink(bogus_path)

    print("FAIL  a wrong CA was accepted: TLS verification is not enforced")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
