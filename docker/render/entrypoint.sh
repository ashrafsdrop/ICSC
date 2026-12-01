#!/bin/bash
# Container entrypoint for the combined JupyterLab + CTFd Render image.
#
# Responsibilities, in order:
#   1. Validate required environment (fail closed, never invent credentials).
#   2. Prepare the persistent data directories and the notebook work dir.
#   3. Render nginx.conf for the Render-assigned PORT and syntax-check it.
#   4. Run supervisord as a child and translate an unrecoverable child failure
#      into a non-zero container exit, while still handling SIGTERM/SIGINT.
#
# supervisord remains the actual process manager for nginx, JupyterLab, CTFd
# and the health aggregator (see /etc/supervisor/supervisord.conf).
#
# This script never deletes user data. The only filesystem moves it makes are
# into /data (the Render disk) or into a timestamped backup path.
set -uo pipefail

log() { printf '[gateway] %s\n' "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

# --- 1. Configuration ------------------------------------------------------
PORT="${PORT:-10000}"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "PORT must be numeric, got '$PORT'"
(( PORT >= 1 && PORT <= 65535 )) || die "PORT out of range: $PORT"
case "$PORT" in
    18012|18013|19099)
        die "PORT=$PORT is reserved by Render; choose a different PORT"
        ;;
esac

require() {
    local name="$1" hint="$2"
    [ -n "${!name:-}" ] || die "$name is not set ($hint)"
}

require SECRET_KEY "CTFd session signing key, e.g. openssl rand -base64 48"
require DATABASE_URL "TiDB connection string, with ssl_ca=/opt/ctfd-ca/tidb-ca.pem"
require JUPYTER_TOKEN "JupyterLab authentication token, e.g. openssl rand -hex 24"
require TRUSTED_HOSTS "<service>.onrender.com,localhost,127.0.0.1"

# The in-container health probe and the CTFd start script talk to CTFd on
# 127.0.0.1, so that host must always be accepted or /healthz can never be 200.
hosts_squashed="${TRUSTED_HOSTS// /}"
case ",$hosts_squashed," in
    *,127.0.0.1,*)
        ;;
    *)
        die "TRUSTED_HOSTS must include 127.0.0.1 for internal health checks (got '${TRUSTED_HOSTS}')"
        ;;
esac

if [[ "${DATABASE_URL}" == mysql* && "${DATABASE_URL}" != *ssl_ca=* ]]; then
    log "WARNING: DATABASE_URL has no ssl_ca parameter; TLS verification to TiDB is disabled"
fi
if [ "${APPLICATION_ROOT:-}" != "/ctf" ]; then
    log "WARNING: APPLICATION_ROOT='${APPLICATION_ROOT:-}' but nginx serves CTFd under /ctf"
fi
if [[ "${REVERSE_PROXY:-}" != *",1" ]]; then
    log "WARNING: REVERSE_PROXY='${REVERSE_PROXY:-}' does not trust X-Forwarded-Prefix (expected 1,1,1,0,1)"
fi

# --- 2. Persistent data ----------------------------------------------------
# /data is the Render disk mount path. On a service without a disk these are
# ordinary container directories: still functional, just not persistent.
mkdir -p /data/uploads /data/logs /data/work \
         /data/jupyter/config /data/jupyter/data

chown 1001:1001 /data/uploads /data/logs 2>/dev/null \
    || log "WARNING: could not chown /data/uploads,/data/logs"
chown 1000:1000 /data/work /data/jupyter 2>/dev/null \
    || log "WARNING: could not chown /data/work,/data/jupyter"
chmod 0770 /data/uploads /data/logs /data/work /data/jupyter 2>/dev/null || true

# JupyterLab settings and installed extensions belong to the operator, so they
# live on the disk too (JUPYTER_CONFIG_DIR / JUPYTER_DATA_DIR, set in the image).
mkdir -p /data/jupyter/config /data/jupyter/data
chown -R 1000:1000 /data/jupyter 2>/dev/null || true

# /home/jovyan/work must be the disk. If the image ever contains a real
# directory there (an older layer, a derived image), seed the empty disk from
# it once and then MOVE it aside with a timestamp - never delete it.
if [ -e /home/jovyan/work ] && [ ! -L /home/jovyan/work ]; then
    if [ -d /home/jovyan/work ] \
        && [ -n "$(ls -A /home/jovyan/work 2>/dev/null)" ] \
        && [ -z "$(ls -A /data/work 2>/dev/null)" ]; then
        log "first boot: seeding /data/work from the image's /home/jovyan/work"
        cp -a /home/jovyan/work/. /data/work/ 2>/dev/null \
            || log "WARNING: could not seed /data/work (copy failed)"
        chown -R 1000:1000 /data/work 2>/dev/null || true
    fi
    backup="/home/jovyan/work.image.$(date -u +%Y%m%dT%H%M%SZ)"
    mv /home/jovyan/work "$backup" 2>/dev/null \
        && log "moved the image's /home/jovyan/work to ${backup} (nothing deleted)"
fi
ln -sfn /data/work /home/jovyan/work
chown -h 1000:1000 /home/jovyan/work 2>/dev/null || true
mkdir -p /home/jovyan/.jupyter /home/jovyan/.local/share/jupyter
chown 1000:1000 /home/jovyan /home/jovyan/.jupyter /home/jovyan/.local/share 2>/dev/null || true

log "persistent paths: notebooks=/data/work uploads=/data/uploads logs=/data/logs jupyter-settings=/data/jupyter"
if [ -z "$(ls -A /data/work 2>/dev/null)" ]; then
    log "NOTE: /data/work is empty. If this is a migration, copy the old JupyterLab files in first (see docs/render-combined.md)."
fi

# --- 3. nginx --------------------------------------------------------------
# Only the public port is templated; everything else in the file is nginx
# syntax, so envsubst is restricted to exactly PORT.
envsubst '$PORT' < /opt/render/nginx.conf.template > /etc/nginx/nginx.conf \
    || die "could not render /etc/nginx/nginx.conf"
/usr/sbin/nginx -t -c /etc/nginx/nginx.conf || die "nginx configuration test failed"
log "nginx will listen on 0.0.0.0:${PORT}; JupyterLab on 127.0.0.1:${JUPYTER_PORT:-8888}; CTFd on 127.0.0.1:${CTFD_PORT:-8000}"

# --- 4. Supervise ----------------------------------------------------------
rm -f /tmp/gateway-fatal

/usr/bin/supervisord -c /etc/supervisor/supervisord.conf -n &
SUPERVISOR_PID=$!

# SIGTERM/SIGINT = operator or platform shutdown (Render, docker stop):
# forward it and exit with supervisord's status. SIGUSR1 = the fail-fast
# listener saw an unrecoverable service failure: forward it too, but exit 70
# so the platform restarts the instance instead of treating it as a clean stop.
fatal=0
stopping=0
on_stop_signal() {
    stopping=1
    log "received shutdown signal, stopping services"
    kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
}
on_fatal_signal() {
    # A child in BACKOFF becomes FATAL when supervisord stops it. If this
    # instance is already shutting down on purpose, that is not a failure.
    if [ "$stopping" -eq 1 ]; then
        log "ignoring fail-fast signal during shutdown"
        return
    fi
    fatal=1
    log "fail-fast: stopping services after an unrecoverable service failure"
    kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
}
trap on_stop_signal TERM INT QUIT
trap on_fatal_signal USR1

status=0
while true; do
    wait "$SUPERVISOR_PID"
    status=$?
    if ! kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
        break
    fi
    # wait(2) was interrupted by a trapped signal; keep waiting for the child.
done

if [ "$fatal" -eq 1 ] || [ -f /tmp/gateway-fatal ]; then
    log "a supervised service failed unrecoverably; exiting non-zero so Render restarts the instance"
    cat /tmp/gateway-fatal >&2 || true
    exit 70
fi

log "supervisord exited with status ${status}"
exit "$status"
