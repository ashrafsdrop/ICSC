#!/bin/bash
# Standalone Render startup wrapper for CTFd 3.8.9 + TiDB Cloud Serverless.
#
# The stock CTFd entrypoint hardcodes 0.0.0.0:8000. Render injects PORT and
# routes traffic only to that port, so this wrapper keeps CTFd's startup
# sequence but binds gunicorn to 0.0.0.0:${PORT}.
#
# Order:
#   1. Validate required environment and fail closed.
#   2. Create ephemeral, writable upload/log directories.
#   3. Wait for the database (CTFd's own ping.py).
#   4. Bootstrap the TiDB schema idempotently (no-op once stamped).
#   5. Apply any pending Alembic migrations (normally a no-op).
#   6. exec gunicorn so it becomes PID 1 and receives SIGTERM directly.
#
# Escape hatches:
#   SKIP_DB_PING=true       skip the wait loop (emergency only)
#   SKIP_BOOTSTRAP=true     skip schema bootstrap (after verifying the stamp)
#   ALLOW_INSECURE_DB=true  test-only: permit a MySQL URL without ssl_ca.
#                           Never set this on Render; production requires TLS.
set -euo pipefail

log() { printf '[render-ctfd] %s\n' "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

require() {
    local name="$1" hint="$2"
    [ -n "${!name:-}" ] || die "$name is not set ($hint)"
}

PORT="${PORT:-8000}"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "PORT must be numeric, got '$PORT'"
(( PORT >= 1 && PORT <= 65535 )) || die "PORT out of range: $PORT"
case "$PORT" in
    18012|18013|19099)
        die "PORT=$PORT is reserved by Render; choose a different PORT"
        ;;
esac

require SECRET_KEY "CTFd session signing key, e.g. openssl rand -base64 48"
require DATABASE_URL "TiDB connection string, with ssl_ca=/opt/ctfd-ca/tidb-ca.pem"
require TRUSTED_HOSTS "<service>.onrender.com,localhost,127.0.0.1"

# Normalize and augment the Host allow-list. Render supplies the exact public
# hostname; adding it here avoids a manual dashboard edit after the first
# deploy. 127.0.0.1 is needed by the in-container Docker health probe.
TRUSTED_HOSTS="${TRUSTED_HOSTS// /}"
[[ "$TRUSTED_HOSTS" != *"*"* ]] || die "TRUSTED_HOSTS must not contain a wildcard"
for host in 127.0.0.1 "${RENDER_EXTERNAL_HOSTNAME:-}"; do
    [ -n "$host" ] || continue
    case ",$TRUSTED_HOSTS," in
        *",$host,"*) ;;
        *) TRUSTED_HOSTS="${TRUSTED_HOSTS:+$TRUSTED_HOSTS,}$host" ;;
    esac
done
export TRUSTED_HOSTS

# Fail closed on the TiDB TLS contract. The local integration suite is the only
# caller allowed to opt out, with an explicit throwaway-MySQL flag.
case "$DATABASE_URL" in
    mysql+pymysql://*) ;;
    *://*) die "DATABASE_URL must use mysql+pymysql:// (got ${DATABASE_URL%%://*})" ;;
    *) die "DATABASE_URL must use mysql+pymysql:// (missing scheme)" ;;
esac
if [[ "$DATABASE_URL" != *ssl_ca=* ]]; then
    if [ "${ALLOW_INSECURE_DB:-false}" != "true" ]; then
        die "DATABASE_URL must include ssl_ca=/opt/ctfd-ca/tidb-ca.pem (TLS verification)"
    fi
    log "WARNING: ALLOW_INSECURE_DB=true -> database TLS verification is disabled (test only)"
fi
if [[ "$DATABASE_URL" == *ssl_ca=* ]]; then
    python - <<'PY'
import os
import sys
import urllib.parse

url = os.environ["DATABASE_URL"]
try:
    parts = urllib.parse.urlsplit("//" + url.split("://", 1)[1])
    query = dict(urllib.parse.parse_qsl(parts.query))
except Exception:
    sys.exit("could not parse DATABASE_URL")

ca = query.get("ssl_ca", "")
if not ca:
    sys.exit("DATABASE_URL has no ssl_ca")
if not os.path.isfile(ca):
    sys.exit(f"ssl_ca file not found: {ca}")
PY
fi

# Ephemeral, writable locations. No Render disk is used or required.
UPLOAD_FOLDER="${UPLOAD_FOLDER:-/tmp/ctfd/uploads}"
LOG_FOLDER="${LOG_FOLDER:-/tmp/ctfd/logs}"
export UPLOAD_FOLDER LOG_FOLDER
mkdir -p "$UPLOAD_FOLDER" "$LOG_FOLDER"
[ -w "$UPLOAD_FOLDER" ] || die "UPLOAD_FOLDER is not writable: $UPLOAD_FOLDER"
[ -w "$LOG_FOLDER" ] || die "LOG_FOLDER is not writable: $LOG_FOLDER"

cd /opt/CTFd

if [ "${SKIP_DB_PING:-false}" != "true" ]; then
    log "waiting for the database to accept connections"
    python ping.py
else
    log "SKIP_DB_PING=true -> skipping database wait"
fi

if [ "${SKIP_BOOTSTRAP:-false}" != "true" ]; then
    log "ensuring the CTFd schema is at the expected Alembic head"
    python /opt/ctfd-bootstrap/bootstrap.py
else
    log "SKIP_BOOTSTRAP=true -> skipping schema bootstrap"
fi

log "applying pending CTFd migrations (no-op once stamped)"
flask db upgrade

log "starting gunicorn on 0.0.0.0:${PORT} with ${WORKERS:-1} worker(s)"
exec gunicorn 'render_wsgi:application' \
    --bind "0.0.0.0:${PORT}" \
    --workers "${WORKERS:-1}" \
    --worker-class "${WORKER_CLASS:-gevent}" \
    --worker-tmp-dir /dev/shm \
    --access-logfile "${ACCESS_LOG:--}" \
    --error-logfile "${ERROR_LOG:--}" \
    --graceful-timeout "${GRACEFUL_TIMEOUT:-10}" \
    --timeout "${GUNICORN_TIMEOUT:-120}"
