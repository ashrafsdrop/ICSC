#!/usr/bin/env python3
"""Container-local health probe for the standalone Render CTFd image.

The probe talks to gunicorn over loopback on Render's injected PORT and uses
the same /healthz endpoint as Render's own health check. It fails closed on any
connection error or non-200 response.
"""

from __future__ import annotations

import os
import sys
import urllib.request

PORT = os.environ.get("PORT", "8000")
URL = f"http://127.0.0.1:{PORT}/healthz"

try:
    request = urllib.request.Request(URL, headers={"Host": f"127.0.0.1:{PORT}"})
    with urllib.request.urlopen(request, timeout=5) as response:
        status = response.status
        response.read(32)
except Exception as exc:  # noqa: BLE001 - any failure means "unhealthy"
    print(f"healthcheck failed: {exc}", file=sys.stderr)
    sys.exit(1)

if status != 200:
    print(f"healthcheck failed: HTTP {status}", file=sys.stderr)
    sys.exit(1)

print("OK")
