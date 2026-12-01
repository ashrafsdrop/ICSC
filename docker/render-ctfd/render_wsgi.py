#!/usr/bin/env python3
"""Gunicorn WSGI entrypoint for the standalone Render CTFd image.

Normal requests are delegated to CTFd. ``/healthz`` is answered here with
200/503 semantics and uses CTFd's own cached health checks, so Render's probe
does not open a new database connection on every request. The endpoint never
returns configuration, credentials or exception text.
"""

from __future__ import annotations

import os

# Match CTFd's own wsgi.py: patch before importing the app. Gunicorn's gevent
# worker normally patches first, but doing it here keeps the module safe when
# it is imported directly by a test or a different worker class.
if not os.getenv("FLASK_RUN_FROM_CLI"):
    from gevent import monkey

    monkey.patch_all()

from werkzeug.exceptions import SecurityError  # noqa: E402
from werkzeug.wsgi import get_host  # noqa: E402

from CTFd import create_app  # noqa: E402
from CTFd.utils.health import check_config, check_database  # noqa: E402

app = create_app()
TRUSTED_HOSTS = [
    host.strip()
    for host in os.environ.get("TRUSTED_HOSTS", "").split(",")
    if host.strip()
]


def _host_is_trusted(environ) -> bool:
    """Reject an untrusted Host before CTFd can turn the error into a 500.

    The entrypoint always supplies TRUSTED_HOSTS and appends 127.0.0.1 plus
    Render's public hostname. If the variable is somehow absent, leave CTFd's
    own validation in charge rather than inventing an allow-list.
    """
    if not TRUSTED_HOSTS:
        return True
    try:
        get_host(environ, TRUSTED_HOSTS)
        return True
    except SecurityError:
        return False


def _healthy() -> bool:
    """Run CTFd's cached database + cache checks; any failure means unhealthy."""
    try:
        with app.app_context():
            return bool(check_database()) and bool(check_config())
    except Exception:  # noqa: BLE001 - health probes must not leak details
        return False


def application(environ, start_response):
    """WSGI callable used by Gunicorn (``render_wsgi:application``)."""
    if not _host_is_trusted(environ):
        body = b"Bad Host\n"
        start_response(
            "400 Bad Request",
            [
                ("Content-Type", "text/plain; charset=utf-8"),
                ("Content-Length", str(len(body))),
                ("Cache-Control", "no-store"),
            ],
        )
        return [body]

    if environ.get("PATH_INFO") == "/healthz":
        healthy = _healthy()
        body = b"OK\n" if healthy else b"ERR\n"
        status = "200 OK" if healthy else "503 Service Unavailable"
        headers = [
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Content-Length", str(len(body))),
            ("Cache-Control", "no-store"),
        ]
        start_response(status, headers)
        return [body]
    return app(environ, start_response)
