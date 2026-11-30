#!/usr/bin/env python3
"""Container-local health check for the Northflank image.

The request goes to 127.0.0.1:8000, so the Host header is always
``127.0.0.1:8000``. That value must be present in TRUSTED_HOSTS (the documented
Northflank value includes it), which avoids depending on the internal Host
header a platform probe might send.
"""

import sys
import urllib.request

URL = "http://127.0.0.1:8000/healthcheck"

try:
    with urllib.request.urlopen(URL, timeout=4) as response:
        ok = response.status == 200
except Exception as exc:  # noqa: BLE001 - any failure means "unhealthy"
    print(f"healthcheck failed: {exc}", file=sys.stderr)
    sys.exit(1)

if not ok:
    print("healthcheck failed: non-200 response", file=sys.stderr)
    sys.exit(1)
