#!/usr/bin/env bash
# health-check.sh - one-shot health probe; exit 0 = healthy, 1 = unhealthy.
set -euo pipefail
code=$(curl -fsS -o /tmp/ctfd_health_body -w "%{http_code}" http://127.0.0.1:8000/healthcheck || true)
if [ "$code" = "200" ]; then
  echo "HEALTH OK (200 $(cat /tmp/ctfd_health_body))"
  rm -f /tmp/ctfd_health_body
  exit 0
fi
rm -f /tmp/ctfd_health_body
echo "HEALTH FAIL (http=${code:-none})" >&2
exit 1
