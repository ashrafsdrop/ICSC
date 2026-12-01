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
set -uo pipefail

log() { printf '[gateway] %s\n' "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

PORT="${PORT:-10000}"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "PORT must be numeric, got '$PORT'"
(( PORT >= 1 && PORT <= 65535 )) || die "PORT out of range: $PORT"

# CTFd cannot start without these, and JupyterLab must never start without
# authentication, so refuse to start the container at all.
[ -n "${SECRET_KEY:-}" ] || die "SECRET_KEY is not set (CTFd session signing key)"
[ -n "${DATABASE_URL:-}" ] || die "DATABASE_URL is not set (TiDB Cloud connection string)"
[ -n "${JUPYTER_TOKEN:-}" ] || die "JUPYTER_TOKEN is not set (JupyterLab authentication token)"

if [[ "${DATABASE_URL}" == mysql* && "${DATABASE_URL}" != *ssl_ca=* ]]; then
    log "WARNING: DATABASE_URL has no ssl_ca parameter; TLS verification to TiDB is disabled"
fi
if [ "${APPLICATION_ROOT:-}" != "/ctf" ]; then
    log "WARNING: APPLICATION_ROOT='${APPLICATION_ROOT:-}' but nginx serves CTFd under /ctf"
fi
if [[ "${REVERSE_PROXY:-}" != *",1" ]]; then
    log "WARNING: REVERSE_PROXY='${REVERSE_PROXY:-}' does not trust X-Forwarded-Prefix (expected 1,1,1,0,1)"
fi
case ",${TRUSTED_HOSTS:-}," in
    *,127.0.0.1,*) : ;;
    *) log "WARNING: TRUSTED_HOSTS does not include 127.0.0.1; internal health checks will get HTTP 400" ;;
esac

# --- Persistent data -------------------------------------------------------
# /data is the Render disk mount path. On a service without a disk these are
# ordinary container directories: still functional, just not persistent.
mkdir -p /data/uploads /data/logs /data/work
chown 1001:1001 /data/uploads /data/logs 2>/dev/null || log "WARNING: could not chown /data/uploads,/data/logs"
chown 1000:1000 /data/work 2>/dev/null || log "WARNING: could not chown /data/work"
chmod 0770 /data/uploads /data/logs /data/work 2>/dev/null || true

# Notebook working directory. It is a symlink so the path JupyterLab (and the
# operator) sees stays /home/jovyan/work across image rebuilds.
mkdir -p /home/jovyan/.jupyter /home/jovyan/.local/share/jupyter
ln -sfn /data/work /home/jovyan/work
chown 1000:1000 /home/jovyan /home/jovyan/.jupyter /home/jovyan/.local/share 2>/dev/null || true
chown -h 1000:1000 /home/jovyan/work 2>/dev/null || true

# --- nginx ----------------------------------------------------------------
# Only the public port is templated; everything else in the file is nginx
# syntax, so envsubst is restricted to exactly PORT.
envsubst '$PORT' < /opt/render/nginx.conf.template > /etc/nginx/nginx.conf \
    || die "could not render /etc/nginx/nginx.conf"
/usr/sbin/nginx -t -c /etc/nginx/nginx.conf || die "nginx configuration test failed"
log "nginx will listen on 0.0.0.0:${PORT}; JupyterLab on 127.0.0.1:${JUPYTER_PORT:-8888}; CTFd on 127.0.0.1:${CTFD_PORT:-8000}"

# --- Supervise ------------------------------------------------------------
rm -f /tmp/gateway-fatal

/usr/bin/supervisord -c /etc/supervisor/supervisord.conf -n &
SUPERVISOR_PID=$!

# SIGTERM/SIGINT = operator or platform shutdown (Render, docker stop):
# forward it and exit with supervisord's status. SIGUSR1 = the fail-fast
# listener saw an unrecoverable service failure: forward it too, but exit 70
# so the platform restarts the instance instead of treating it as a clean stop.
fatal=0
on_stop_signal() {
    log "received shutdown signal, stopping services"
    kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
}
on_fatal_signal() {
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
