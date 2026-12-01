#!/usr/bin/env python3
"""Health aggregator for the combined JupyterLab + CTFd Render image.

nginx proxies ``GET /healthz`` here, and Render's HTTP health check points at
that path. A 200 response means everything that matters is working:

* supervisord reports every supervised program RUNNING (catches a process that
  died and is in BACKOFF/FATAL, even if its port still answers briefly);
* CTFd's own ``/healthcheck`` returns 200 (which itself verifies the TiDB
  connection and the cache);
* JupyterLab's login page returns 200.

Anything else returns 503 with a per-component report, so a half-dead
deployment is never reported healthy.

Run standalone as a one-shot probe (Docker HEALTHCHECK):

    python /opt/render/healthserver.py --check
"""

from __future__ import annotations

import json
import subprocess
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 9101

CTFD_HEALTH_URL = "http://127.0.0.1:8000/healthcheck"
JUPYTER_HEALTH_URL = "http://127.0.0.1:8888/login"

# Programs that must be alive before this deployment is healthy.
REQUIRED_PROGRAMS = ("ctfd", "jupyter", "nginx", "health")
# STARTING is accepted: the process is alive and doing its startup work, which
# keeps a slow first boot from looking like a failure. BACKOFF/FATAL/STOPPED/
# EXITED are rejected, so a crash-looping service is still unhealthy.
ALLOWED_STATES = {"RUNNING", "STARTING"}


def _http_status(url: str, timeout: float = 8.0) -> int | None:
    """Return the HTTP status for url, or None if the request failed."""
    # The Host header is explicit so CTFd's TRUSTED_HOSTS check is satisfied
    # without depending on how the request was addressed.
    host = url.split("//", 1)[1].split("/", 1)[0]
    request = urllib.request.Request(url, headers={"Host": host})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status
    except urllib.error.HTTPError as exc:
        return exc.code
    except Exception:  # noqa: BLE001 - any failure means "not healthy"
        return None


def supervisor_states() -> dict[str, str]:
    """Map program name -> supervisor state, or {} if supervisorctl failed."""
    try:
        result = subprocess.run(
            ["supervisorctl", "-c", "/etc/supervisor/supervisord.conf", "status"],
            capture_output=True,
            text=True,
            timeout=10,
        )
    except Exception:  # noqa: BLE001
        return {}

    states: dict[str, str] = {}
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and not line.startswith("supervisorctl"):
            states[parts[0]] = parts[1]
    return states


def collect() -> tuple[bool, dict]:
    checks: dict[str, object] = {}

    states = supervisor_states()
    processes_ok = bool(states) and all(
        states.get(name) in ALLOWED_STATES for name in REQUIRED_PROGRAMS
    )
    checks["supervisord"] = {
        "ok": processes_ok,
        "states": states or "unavailable",
    }

    ctfd_status = _http_status(CTFD_HEALTH_URL)
    checks["ctfd"] = {"ok": ctfd_status == 200, "status": ctfd_status}

    jupyter_status = _http_status(JUPYTER_HEALTH_URL)
    checks["jupyter"] = {"ok": jupyter_status == 200, "status": jupyter_status}

    healthy = all(bool(value.get("ok")) for value in checks.values())
    return healthy, checks


class Handler(BaseHTTPRequestHandler):
    server_version = "icsc-gateway-health"
    sys_version = ""

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        if self.path.split("?", 1)[0] not in ("/healthz", "/health"):
            self.send_error(404)
            return

        healthy, checks = collect()
        body = json.dumps(
            {"status": "ok" if healthy else "unhealthy", "checks": checks},
            indent=2,
            sort_keys=True,
        ).encode()

        self.send_response(200 if healthy else 503)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        # Render probes this endpoint frequently; keep the container log useful.
        if not args or str(args[1] if len(args) > 1 else "") != "200":
            super().log_message(fmt, *args)


def main() -> int:
    if "--check" in sys.argv[1:]:
        healthy, checks = collect()
        print(json.dumps(checks, sort_keys=True))
        return 0 if healthy else 1

    server = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(f"[health] listening on {LISTEN_HOST}:{LISTEN_PORT}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
