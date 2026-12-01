#!/bin/bash
# CTFd start-up inside the combined Render image.
#
# Mirrors CTFd 3.8.9's own docker-entrypoint.sh, with three deliberate changes:
#   * gunicorn binds 127.0.0.1:8000 (nginx is the only public listener);
#   * the TiDB-safe schema bootstrap runs first (see scripts/bootstrap-tidb.py;
#     TiDB cannot replay CTFd's legacy *_ibfk_* migrations);
#   * graceful shutdown gets enough time for in-flight submissions.
#
# It runs as UID 1001, exactly like the official image.
set -euo pipefail

log() { printf '[ctfd] %s\n' "$*" >&2; }

cd /opt/CTFd

WORKERS="${WORKERS:-1}"
WORKER_CLASS="${WORKER_CLASS:-gevent}"
ACCESS_LOG="${ACCESS_LOG:--}"
ERROR_LOG="${ERROR_LOG:--}"
CTFD_PORT="${CTFD_PORT:-8000}"
export SKIP_DB_PING="${SKIP_DB_PING:-false}"

log "waiting for the database to accept connections"
if [ "$SKIP_DB_PING" = "false" ]; then
    python ping.py
fi

if [ "${SKIP_BOOTSTRAP:-false}" != "true" ]; then
    log "ensuring the CTFd schema is at the expected Alembic head (idempotent)"
    python /opt/ctfd-bootstrap/bootstrap.py
else
    log "SKIP_BOOTSTRAP=true -> skipping schema bootstrap"
fi

log "applying database migrations (no-op once stamped)"
flask db upgrade

log "starting gunicorn on 127.0.0.1:${CTFD_PORT} (workers=${WORKERS}, class=${WORKER_CLASS})"
exec gunicorn 'CTFd:create_app()' \
    --bind "127.0.0.1:${CTFD_PORT}" \
    --workers "$WORKERS" \
    --worker-class "$WORKER_CLASS" \
    --worker-tmp-dir /dev/shm \
    --access-logfile "$ACCESS_LOG" \
    --error-logfile "$ERROR_LOG" \
    --graceful-timeout 25 \
    --timeout 120
