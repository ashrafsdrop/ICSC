#!/usr/bin/env bash
# start.sh - validate config, bootstrap the TiDB schema, start CTFd, health-check.
# Usage: bash scripts/start.sh
set -euo pipefail
cd "$(dirname "$0")/.."

compose() { docker compose "$@"; }

gen_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 64 | tr -d '\n'
  else
    head -c 64 /dev/urandom | base64 | tr -d '\n'
  fi
}

echo "[1/4] Checking .env"
if [ ! -f .env ]; then
  cp .env.example .env
  echo "  Created .env from .env.example"
fi
if grep -q "__SET_THIS_TO_A_RANDOM_128_CHAR_VALUE__" .env; then
  secret=$(gen_secret)
  # Use a temp file so we never rely on sed escaping of arbitrary base64.
  awk -v s="$secret" '{ if ($0 ~ /^SECRET_KEY=__SET_THIS_TO_A_RANDOM_128_CHAR_VALUE__$/) print "SECRET_KEY=" s; else print }' .env > .env.tmp
  mv .env.tmp .env
  chmod 600 .env 2>/dev/null || true
  echo "  Generated a new SECRET_KEY in .env"
fi
if grep -qE "DATABASE_URL=.*(<PASSWORD>|<HOST>|<USER>)" .env; then
  echo "ERROR: DATABASE_URL in .env still has placeholders." >&2
  exit 1
fi
if ! grep -q "DATABASE_URL=mysql+pymysql://" .env; then
  echo "ERROR: DATABASE_URL in .env must start with mysql+pymysql://" >&2
  exit 1
fi

compose config --quiet
echo "  compose config valid"

echo "[2/4] Bootstrapping TiDB schema (idempotent)"
compose run --rm --no-deps --entrypoint python ctfd /opt/ctfd-bootstrap/bootstrap.py

echo "[3/4] Starting CTFd"
compose up -d

echo "[4/4] Waiting for /healthcheck (up to 180s)"
ok=0
for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null http://127.0.0.1:8000/healthcheck 2>/dev/null; then ok=1; break; fi
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  echo "ERROR: CTFd did not become healthy. Recent logs:" >&2
  compose logs --tail=100 ctfd || true
  exit 1
fi

echo "OK: CTFd is up on http://127.0.0.1:8000/"
echo "    First visit: /setup to create the administrator account."
echo "    Public access: put an HTTPS reverse proxy in front (docs/deployment.md)."
compose ps
