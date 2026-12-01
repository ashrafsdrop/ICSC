#!/usr/bin/env bash
# Build and exercise the combined image locally.
#
#   bash tests/run-local.sh          # build, test, tear down
#   KEEP=1 bash tests/run-local.sh   # leave containers running for inspection
#   SKIP_BUILD=1 bash tests/run-local.sh
#
# Uses a throwaway MySQL 8 container as the database (same protocol as TiDB,
# same schema bootstrap path) so no production TiDB data is ever touched.
# TiDB TLS is verified separately by tests/tidb-tls-check.py.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-icsc-combined:test}"
APP=icsc-combined-app
DB=icsc-combined-mysql
NET=icsc-combined-net
VOL=icsc-combined-data
HOST_PORT="${HOST_PORT:-18080}"
ART=tests/.artifacts
KEEP="${KEEP:-0}"
SKIP_BUILD="${SKIP_BUILD:-0}"
# Host Python used by the integration scripts. Override on systems where the
# interpreter is only available as python3 or python.exe (Git Bash on Windows).
PYTHON="${PYTHON:-python}"
if ! command -v "$PYTHON" >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  PYTHON=python3
fi
JUPYTER_TOKEN="integration-jupyter-token-0123456789"
CTF_ADMIN_PASSWORD='IntegrationAdmin!23'
BASE_URL="http://127.0.0.1:${HOST_PORT}"

mkdir -p "$ART"

cleanup() {
  rc=$?
  if [ "$KEEP" = "1" ]; then
    echo "[test] KEEP=1: leaving $APP, $DB and volume $VOL in place (port ${HOST_PORT})"
    return "$rc"
  fi
  docker rm -f "$APP" >/dev/null 2>&1 || true
  docker rm -f "$DB" >/dev/null 2>&1 || true
  docker volume rm "$VOL" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  return "$rc"
}
trap cleanup EXIT

wait_for_health() {
  local tries="${1:-100}"
  for _ in $(seq 1 "$tries"); do
    if curl -fsS -o /dev/null "${BASE_URL}/healthz" 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

start_app() {
  docker run -d --name "$APP" --network "$NET" \
    -p "127.0.0.1:${HOST_PORT}:10000" \
    -v "${VOL}:/data" \
    -e PORT=10000 \
    -e SECRET_KEY="integration-secret-key-only-for-tests-0123456789" \
    -e DATABASE_URL="mysql+pymysql://root:integration@${DB}:3306/ctfd?charset=utf8mb4" \
    -e TRUSTED_HOSTS="127.0.0.1,localhost" \
    -e JUPYTER_TOKEN="$JUPYTER_TOKEN" \
    "$IMAGE" >/dev/null
}

echo "==> build"
if [ "$SKIP_BUILD" != "1" ]; then
  docker build -f Dockerfile.render -t "$IMAGE" . 2>&1 | tee "$ART/build.log" | tail -20
  echo "    (full log: $ART/build.log)"
else
  echo "    skipped (SKIP_BUILD=1)"
fi

echo "==> fresh database + data volume"
docker rm -f "$APP" "$DB" >/dev/null 2>&1 || true
docker network rm "$NET" >/dev/null 2>&1 || true
docker volume rm "$VOL" >/dev/null 2>&1 || true
docker network create "$NET" >/dev/null
docker volume create "$VOL" >/dev/null

docker run -d --name "$DB" --network "$NET" \
  -e MYSQL_ROOT_PASSWORD=integration \
  -e MYSQL_DATABASE=ctfd \
  mysql:8.4 >/dev/null

for _ in $(seq 1 60); do
  if docker exec "$DB" mysqladmin ping -h127.0.0.1 -uroot -pintegration --silent >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
docker exec "$DB" mysqladmin ping -h127.0.0.1 -uroot -pintegration --silent >/dev/null

echo "==> start container (public port ${HOST_PORT} -> nginx 10000)"
start_app

if ! wait_for_health; then
  echo "!! container did not become healthy" >&2
  docker logs "$APP" >"$ART/boot.log" 2>&1 || true
  tail -80 "$ART/boot.log" >&2
  exit 1
fi
echo "    healthy"

echo "==> only nginx's port may be published"
mapping=$(docker port "$APP")
echo "    docker port: $(tr '\n' ' ' <<<"$mapping")"
if ! grep -qx "10000/tcp -> 127.0.0.1:${HOST_PORT}" <<<"$mapping"; then
  echo "!! unexpected published ports" >&2
  exit 1
fi
if grep -qE '^(8000|8888)/tcp' <<<"$mapping"; then
  echo "!! an internal port is published" >&2
  exit 1
fi
# From another container on the same network, 8000/8888 must refuse and only
# 10000 may answer: they are bound to 127.0.0.1 inside the app container.
docker run --rm --network "$NET" --entrypoint python "$IMAGE" -c "
import socket, sys

def probe(port):
    s = socket.socket()
    s.settimeout(3)
    try:
        s.connect(('${APP}', port))
        return True
    except OSError:
        return False
    finally:
        s.close()

for port in (8000, 8888):
    if probe(port):
        print(f'FAIL  {port}/tcp is reachable from another container')
        sys.exit(1)
if not probe(10000):
    print('FAIL  10000/tcp is not reachable from another container')
    sys.exit(1)
print('PASS  only 10000/tcp is reachable; 8000 and 8888 refuse')
"

echo "==> a non-default PORT is honoured"
PORT_APP=icsc-combined-port
PORT_HOST=18083
docker rm -f "$PORT_APP" >/dev/null 2>&1 || true
docker run -d --name "$PORT_APP" --network "$NET" \
  -p "127.0.0.1:${PORT_HOST}:12000" \
  -v "${VOL}:/data" \
  -e PORT=12000 \
  -e SECRET_KEY="integration-secret-key-only-for-tests-0123456789" \
  -e DATABASE_URL="mysql+pymysql://root:integration@${DB}:3306/ctfd?charset=utf8mb4" \
  -e TRUSTED_HOSTS="127.0.0.1,localhost" \
  -e JUPYTER_TOKEN="$JUPYTER_TOKEN" \
  "$IMAGE" >/dev/null
port_ok=0
for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null "http://127.0.0.1:${PORT_HOST}/healthz" 2>/dev/null; then port_ok=1; break; fi
  sleep 2
done
if [ "$port_ok" = "1" ] \
   && docker exec "$PORT_APP" sh -c 'grep -q "listen 12000" /etc/nginx/nginx.conf' \
   && curl -fsS -o /dev/null "http://127.0.0.1:${PORT_HOST}/ctf/healthcheck" 2>/dev/null; then
  echo "PASS  PORT=12000 is used by nginx and proxying works"
else
  echo "FAIL  PORT=12000 was not honoured" >&2
  docker logs "$PORT_APP" >"$ART/port.log" 2>&1 || true
  tail -40 "$ART/port.log" >&2
  exit 1
fi
docker rm -f "$PORT_APP" >/dev/null 2>&1 || true

echo "==> health check detects each application failing"
ctl="supervisorctl -c /etc/supervisor/supervisord.conf"
for program in ctfd jupyter; do
  MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl stop "$program" >/dev/null
  unhealthy=0
  for _ in $(seq 1 10); do
    if ! curl -fsS -o /dev/null "${BASE_URL}/healthz" 2>/dev/null; then unhealthy=1; break; fi
    sleep 1
  done
  if [ "$unhealthy" = "1" ]; then
    echo "PASS  /healthz reports 503 while ${program} is stopped"
  else
    echo "FAIL  /healthz stayed healthy while ${program} was stopped" >&2
    exit 1
  fi
  MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl start "$program" >/dev/null
  if ! wait_for_health 60; then
    echo "FAIL  /healthz did not recover after restarting ${program}" >&2
    exit 1
  fi
  echo "PASS  /healthz recovers after ${program} restarts"
done

echo "==> integration"
BASE_URL="$BASE_URL" JUPYTER_TOKEN="$JUPYTER_TOKEN" \
  CTF_ADMIN_PASSWORD="$CTF_ADMIN_PASSWORD" STATE_PATH="$ART/state.json" \
  "$PYTHON" tests/integration.py

echo "==> persistence: write a notebook file, restart, verify"
curl -fsS -X PUT \
  -H "Authorization: token ${JUPYTER_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"type":"file","format":"text","content":"persist-me-across-restart"}' \
  "${BASE_URL}/api/contents/persist-me-across-restart.txt" >/dev/null
echo "PASS  wrote /api/contents/persist-me-across-restart.txt"

docker restart "$APP" >/dev/null
if ! wait_for_health; then
  echo "!! container did not become healthy after restart" >&2
  docker logs "$APP" >"$ART/restart.log" 2>&1 || true
  tail -80 "$ART/restart.log" >&2
  exit 1
fi
BASE_URL="$BASE_URL" JUPYTER_TOKEN="$JUPYTER_TOKEN" STATE_PATH="$ART/state.json" \
  "$PYTHON" tests/post_restart.py

echo "==> graceful shutdown (SIGTERM to PID 1, with a running kernel)"
# A live kernel is the slowest thing JupyterLab has to tear down, so test the
# shutdown budget with one running.
curl -fsS -X POST -H "Authorization: token ${JUPYTER_TOKEN}" \
  -H "Content-Type: application/json" -d '{}' \
  "${BASE_URL}/api/kernels" >/dev/null 2>&1 || echo "NOTE  could not start a kernel before shutdown"
started_at=$(date +%s)
docker stop -t 45 "$APP" >/dev/null
finished_at=$(date +%s)
shutdown_seconds=$((finished_at - started_at))
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$APP")
if [ "$shutdown_seconds" -lt 45 ]; then
  echo "PASS  shutdown completed in ${shutdown_seconds}s (< 45s Render allowance)"
else
  echo "FAIL  shutdown took ${shutdown_seconds}s (Render allows 45s)" >&2
  exit 1
fi
docker logs "$APP" >"$ART/shutdown.log" 2>&1 || true
if [ "$exit_code" = "0" ]; then
  echo "PASS  graceful shutdown exited 0"
else
  echo "FAIL  graceful shutdown exited ${exit_code}" >&2
  tail -40 "$ART/shutdown.log" >&2
  exit 1
fi
if grep -q "received shutdown signal" "$ART/shutdown.log"; then
  echo "PASS  shutdown was handled by the entrypoint"
else
  echo "FAIL  entrypoint did not log the shutdown signal" >&2
  tail -20 "$ART/shutdown.log" >&2
  exit 1
fi

echo "==> fail-fast: kill CTFd, the container must exit non-zero"
# Use a fresh container rather than restarting the stopped one: Render always
# creates a new instance, and this is the path a crash-loop takes.
docker rm -f "$APP" >/dev/null
start_app
if ! wait_for_health; then
  echo "!! container did not become healthy after start" >&2
  docker logs "$APP" >"$ART/failfast-boot.log" 2>&1 || true
  tail -60 "$ART/failfast-boot.log" >&2
  exit 1
fi

# Pin this case to RUNNING. wait_for_health may return while a program is still
# STARTING (the health aggregator accepts STARTING), and a death during
# STARTING takes supervisord's BACKOFF path instead of EXITED. The BACKOFF path
# has its own deterministic test below.
ctfd_state=""
for _ in $(seq 1 60); do
  ctfd_state=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl status ctfd 2>/dev/null \
    | awk '{print $2}' | tr -d '\r')
  [ "$ctfd_state" = "RUNNING" ] && break
  sleep 1
done
if [ "$ctfd_state" != "RUNNING" ]; then
  echo "!! CTFd never reached RUNNING (state '${ctfd_state}')" >&2
  docker logs "$APP" >"$ART/failfast-boot.log" 2>&1 || true
  tail -60 "$ART/failfast-boot.log" >&2
  exit 1
fi

# Ask supervisord for CTFd's PID (the gunicorn master) and SIGKILL it. This is
# exact; scanning /proc is fragile because this command line also mentions
# gunicorn and dash/sh handle NUL escapes inconsistently.
# MSYS2_ARG_CONV_EXCL stops Git Bash on Windows from rewriting the in-container
# absolute path into a host path; it is a no-op elsewhere.
ctfd_pid=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl pid ctfd | tr -d '\r\n')
if ! [[ "$ctfd_pid" =~ ^[0-9]+$ ]]; then
  echo "!! could not determine the CTFd pid (got '${ctfd_pid}')" >&2
  exit 1
fi
echo "    killing CTFd pid ${ctfd_pid} while RUNNING"
docker exec "$APP" sh -c "kill -9 ${ctfd_pid}"

for _ in $(seq 1 45); do
  if [ "$(docker inspect -f '{{.State.Running}}' "$APP")" != "true" ]; then break; fi
  sleep 1
done
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$APP")
docker logs "$APP" >"$ART/failfast.log" 2>&1 || true
if [ "$exit_code" = "70" ]; then
  echo "PASS  a dead CTFd terminates the container with exit code 70"
else
  echo "FAIL  expected exit code 70, got ${exit_code}" >&2
  tail -40 "$ART/failfast.log" >&2
  exit 1
fi
if grep -q "exiting non-zero so Render restarts" "$ART/failfast.log"; then
  echo "PASS  the failure is reported in the container log"
else
  echo "FAIL  the fatal path was not logged" >&2
  exit 1
fi

echo "==> fail-fast: a CTFd death during startup (BACKOFF) also exits 70"
# Deterministically reproduce the regression: boot a fresh container and
# SIGKILL CTFd before startsecs=10 elapses. supervisord reports this as
# PROCESS_STATE_BACKOFF, never PROCESS_STATE_EXITED. (A `supervisorctl start`
# would wait for RUNNING, so it cannot be used to create this window.)
docker rm -f "$APP" >/dev/null
start_app

# Wait for the event listener itself to be RUNNING so the BACKOFF event cannot
# be missed, but do not wait for the applications: CTFd must still be STARTING.
listener_state=""
for _ in $(seq 1 100); do
  listener_state=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl status failfast 2>/dev/null \
    | awk '{print $2}' | tr -d '\r')
  [ "$listener_state" = "RUNNING" ] && break
  sleep 0.1
done
ctfd_pid=""
ctfd_state=""
for _ in $(seq 1 100); do
  ctfd_pid=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl pid ctfd 2>/dev/null \
    | tr -d '\r\n')
  ctfd_state=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl status ctfd 2>/dev/null \
    | awk '{print $2}' | tr -d '\r')
  if [[ "$ctfd_pid" =~ ^[0-9]+$ ]] && [ "$ctfd_state" = "STARTING" ]; then break; fi
  sleep 0.1
done
if [ "$listener_state" != "RUNNING" ] \
   || ! [[ "$ctfd_pid" =~ ^[0-9]+$ ]] || [ "$ctfd_state" != "STARTING" ]; then
  echo "!! could not catch CTFd in STARTING (listener '${listener_state}', pid '${ctfd_pid}', state '${ctfd_state}')" >&2
  docker logs "$APP" >"$ART/failfast-backoff-boot.log" 2>&1 || true
  tail -40 "$ART/failfast-backoff-boot.log" >&2
  exit 1
fi
echo "    killing CTFd pid ${ctfd_pid} while ${ctfd_state}"
docker exec "$APP" sh -c "kill -9 ${ctfd_pid}"

for _ in $(seq 1 45); do
  if [ "$(docker inspect -f '{{.State.Running}}' "$APP")" != "true" ]; then break; fi
  sleep 1
done
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$APP")
docker logs "$APP" >"$ART/failfast-backoff.log" 2>&1 || true
if [ "$exit_code" = "70" ]; then
  echo "PASS  a CTFd death during STARTING/BACKOFF terminates the container with exit code 70"
else
  echo "FAIL  expected exit code 70, got ${exit_code}" >&2
  tail -40 "$ART/failfast-backoff.log" >&2
  exit 1
fi
if grep -q "PROCESS_STATE_BACKOFF" "$ART/failfast-backoff.log"; then
  echo "PASS  the BACKOFF event was the trigger"
else
  echo "FAIL  the container exited but not via PROCESS_STATE_BACKOFF" >&2
  tail -40 "$ART/failfast-backoff.log" >&2
  exit 1
fi

echo "==> fail-fast: kill JupyterLab, the container must exit non-zero"
docker rm -f "$APP" >/dev/null
start_app
if ! wait_for_health; then
  echo "!! container did not become healthy after start" >&2
  docker logs "$APP" >"$ART/failfast-jupyter-boot.log" 2>&1 || true
  tail -60 "$ART/failfast-jupyter-boot.log" >&2
  exit 1
fi

jupyter_state=""
for _ in $(seq 1 60); do
  jupyter_state=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl status jupyter 2>/dev/null \
    | awk '{print $2}' | tr -d '\r')
  [ "$jupyter_state" = "RUNNING" ] && break
  sleep 1
done
jupyter_pid=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" $ctl pid jupyter | tr -d '\r\n')
if [ "$jupyter_state" != "RUNNING" ] || ! [[ "$jupyter_pid" =~ ^[0-9]+$ ]]; then
  echo "!! could not determine the JupyterLab pid/state (pid '${jupyter_pid}', state '${jupyter_state}')" >&2
  exit 1
fi
echo "    killing JupyterLab pid ${jupyter_pid} while ${jupyter_state}"
docker exec "$APP" sh -c "kill -9 ${jupyter_pid}"

for _ in $(seq 1 45); do
  if [ "$(docker inspect -f '{{.State.Running}}' "$APP")" != "true" ]; then break; fi
  sleep 1
done
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$APP")
docker logs "$APP" >"$ART/failfast-jupyter.log" 2>&1 || true
if [ "$exit_code" = "70" ]; then
  echo "PASS  a dead JupyterLab terminates the container with exit code 70"
else
  echo "FAIL  expected exit code 70, got ${exit_code}" >&2
  tail -40 "$ART/failfast-jupyter.log" >&2
  exit 1
fi
if grep -q "supervised service 'jupyter:jupyter' failed" "$ART/failfast-jupyter.log"; then
  echo "PASS  the JupyterLab failure is reported in the container log"
else
  echo "FAIL  the JupyterLab fatal path was not logged" >&2
  tail -40 "$ART/failfast-jupyter.log" >&2
  exit 1
fi

echo
echo "ALL LOCAL CHECKS PASSED"
