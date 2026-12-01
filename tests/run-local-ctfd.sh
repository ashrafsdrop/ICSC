#!/usr/bin/env bash
# Build and exercise the standalone Render CTFd image locally.
#
#   bash tests/run-local-ctfd.sh          # build, test, tear down
#   KEEP=1 bash tests/run-local-ctfd.sh   # leave containers for inspection
#   SKIP_BUILD=1 bash tests/run-local-ctfd.sh
#
# Uses a throwaway MySQL 8.4 container as the database (same protocol and
# schema-bootstrap path as TiDB) so no production TiDB data is ever touched.
# Production TLS is verified separately by tests/tidb-tls-check.py.
#
# The app container is run without a volume and with a 512 MB memory limit,
# matching the Render Free resource envelope as closely as local Docker can.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-icsc-ctfd:test}"
APP=icsc-ctfd-app
DB=icsc-ctfd-mysql
NET=icsc-ctfd-net
HOST_PORT="${HOST_PORT:-18082}"
APP_PORT="${APP_PORT:-12000}"
ART=tests/.artifacts
KEEP="${KEEP:-0}"
SKIP_BUILD="${SKIP_BUILD:-0}"
CTF_ADMIN_PASSWORD='RenderAdmin!23'
BASE_URL="http://127.0.0.1:${HOST_PORT}"

PYTHON="${PYTHON:-python}"
if ! command -v "$PYTHON" >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  PYTHON=python3
fi

mkdir -p "$ART"

cleanup() {
  rc=$?
  if [ "$KEEP" = "1" ]; then
    echo "[test] KEEP=1: leaving $APP and $DB in place (app port ${HOST_PORT})"
    return "$rc"
  fi
  docker rm -f "$APP" >/dev/null 2>&1 || true
  docker rm -f "$DB" >/dev/null 2>&1 || true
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
    --memory=512m --memory-swap=512m \
    -p "127.0.0.1:${HOST_PORT}:${APP_PORT}" \
    -e PORT="$APP_PORT" \
    -e SECRET_KEY="standalone-integration-secret-key-0123456789" \
    -e DATABASE_URL="mysql+pymysql://root:integration@${DB}:3306/ctfd?charset=utf8mb4" \
    -e TRUSTED_HOSTS="127.0.0.1,localhost" \
    -e RENDER_EXTERNAL_HOSTNAME="icsc-test.onrender.com" \
    -e REVERSE_PROXY="1,1,1,0,0" \
    -e SAFE_MODE=true \
    -e UPLOAD_FOLDER=/tmp/ctfd/uploads \
    -e LOG_FOLDER=/tmp/ctfd/logs \
    -e ALLOW_INSECURE_DB=true \
    "$IMAGE" >/dev/null
}

echo "==> build"
if [ "$SKIP_BUILD" != "1" ]; then
  docker build -f Dockerfile.render-ctfd -t "$IMAGE" . 2>&1 \
    | tee "$ART/build-ctfd.log" | tail -20
  echo "    (full log: $ART/build-ctfd.log)"
else
  echo "    skipped (SKIP_BUILD=1)"
fi

echo "==> fresh throwaway MySQL (no production TiDB)"
docker rm -f "$APP" "$DB" >/dev/null 2>&1 || true
docker network rm "$NET" >/dev/null 2>&1 || true
docker network create "$NET" >/dev/null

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

echo "==> start app with Render-style PORT=${APP_PORT}, no disk, 512 MB limit"
start_app
if ! wait_for_health; then
  echo "!! container did not become healthy" >&2
  docker logs "$APP" >"$ART/boot-ctfd.log" 2>&1 || true
  tail -100 "$ART/boot-ctfd.log" >&2
  exit 1
fi
echo "    healthy"

if MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" python /opt/render-ctfd/healthcheck.py >/dev/null 2>&1; then
  echo "PASS  container-local Docker health probe succeeds"
else
  echo "FAIL  container-local Docker health probe failed" >&2
  exit 1
fi

docker logs "$APP" >"$ART/startup-ctfd.log" 2>&1 || true
if grep -q 'root:integration' "$ART/startup-ctfd.log"; then
  echo "FAIL  database credentials were written to the container log" >&2
  exit 1
fi
echo "PASS  startup log contains no database credentials"

mapping=$(docker port "$APP")
echo "    docker port: $(tr '\n' ' ' <<<"$mapping")"
if ! grep -qx "${APP_PORT}/tcp -> 127.0.0.1:${HOST_PORT}" <<<"$mapping"; then
  echo "FAIL  unexpected published ports: ${mapping}" >&2
  exit 1
fi
echo "PASS  only the Render-injected port ${APP_PORT} is published"

mounts=$(docker inspect -f '{{json .Mounts}}' "$APP")
if [ "$mounts" = "[]" ]; then
  echo "PASS  app container has no mounts (no persistent disk)"
else
  echo "FAIL  app container unexpectedly has mounts: $mounts" >&2
  exit 1
fi

if MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" sh -c '
    set -e
    test -d /tmp/ctfd/uploads
    test -d /tmp/ctfd/logs
    test ! -e /data
' >/dev/null 2>&1; then
  echo "PASS  ephemeral /tmp upload/log dirs exist and /data is absent"
else
  echo "FAIL  expected ephemeral directories were not created" >&2
  exit 1
fi

if MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" sh -c '
    set -e
    for p in /proc/[0-9]*; do
        [ -r "$p/comm" ] || continue
        comm=$(cat "$p/comm" 2>/dev/null || true)
        case "$comm" in
            nginx|supervisord|jupyter*|redis-server|postgres)
                echo "unexpected process: $comm" >&2
                exit 1
                ;;
        esac
    done
    found=0
    for p in /proc/[0-9]*; do
        [ -r "$p/comm" ] || continue
        [ "$(cat "$p/comm" 2>/dev/null || true)" = "gunicorn" ] && found=1
    done
    [ "$found" = "1" ]
' >/dev/null 2>&1; then
  echo "PASS  gunicorn is running; no nginx/supervisor/jupyter/redis/postgres processes"
else
  echo "FAIL  unexpected process list in the app container" >&2
  exit 1
fi

cmdline=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" sh -c 'tr "\0" " " < /proc/1/cmdline')
if grep -q -- "--bind 0.0.0.0:${APP_PORT}" <<<"$cmdline"; then
  echo "PASS  PID 1 is gunicorn bound to 0.0.0.0:${APP_PORT}"
else
  echo "FAIL  PID 1 is not the expected gunicorn command: ${cmdline}" >&2
  exit 1
fi

reverse_proxy=$(MSYS2_ARG_CONV_EXCL='*' docker exec "$APP" \
  python -c 'from CTFd.config import Config; print(Config.REVERSE_PROXY)')
if [ "$reverse_proxy" = "1,1,1,0,0" ]; then
  echo "PASS  CTFd REVERSE_PROXY is 1,1,1,0,0"
else
  echo "FAIL  CTFd REVERSE_PROXY is '$reverse_proxy'" >&2
  exit 1
fi

echo "==> root URL, setup, login, registration, API, upload/download, scoring"
BASE_URL="$BASE_URL" CTF_ADMIN_PASSWORD="$CTF_ADMIN_PASSWORD" \
  STATE_PATH="$ART/state-ctfd.json" \
  "$PYTHON" tests/integration-ctfd.py

echo "==> 30 concurrent browser-like requests (small-event concurrency smoke test)"
BASE_URL="$BASE_URL" "$PYTHON" - <<'PY'
import concurrent.futures
import os
import urllib.request

base = os.environ["BASE_URL"]

def hit(_):
    with urllib.request.urlopen(base + "/", timeout=30) as response:
        return response.status

with concurrent.futures.ThreadPoolExecutor(max_workers=30) as pool:
    statuses = list(pool.map(hit, range(60)))

bad = [status for status in statuses if status not in (200, 302)]
if bad:
    raise SystemExit(f"concurrent requests failed: {bad[:10]}")
print(f"PASS  {len(statuses)} requests with 30 concurrent clients")
PY

echo "==> measured memory (512 MB container limit, after integration + load)"
docker stats --no-stream --format '{{.MemUsage}}' "$APP" | tee "$ART/memory-ctfd.txt"

echo "==> graceful SIGTERM to PID 1"
started_at=$(date +%s)
docker stop -t 20 "$APP" >/dev/null
finished_at=$(date +%s)
shutdown_seconds=$((finished_at - started_at))
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$APP")
docker logs "$APP" >"$ART/shutdown-ctfd.log" 2>&1 || true
if [ "$exit_code" = "0" ] && [ "$shutdown_seconds" -lt 20 ]; then
  echo "PASS  graceful shutdown exited 0 in ${shutdown_seconds}s"
else
  echo "FAIL  shutdown exit=${exit_code} after ${shutdown_seconds}s" >&2
  tail -40 "$ART/shutdown-ctfd.log" >&2
  exit 1
fi
if grep -Eq 'Handling signal|Shutting down' "$ART/shutdown-ctfd.log"; then
  echo "PASS  gunicorn logged the shutdown signal"
else
  echo "FAIL  gunicorn did not log a shutdown signal" >&2
  tail -40 "$ART/shutdown-ctfd.log" >&2
  exit 1
fi

echo "==> /healthz returns 503 when the database is unavailable"
docker start "$APP" >/dev/null
if ! wait_for_health; then
  echo "!! container did not become healthy after restart" >&2
  docker logs "$APP" >"$ART/restart-ctfd.log" 2>&1 || true
  tail -80 "$ART/restart-ctfd.log" >&2
  exit 1
fi
echo "    healthy again after restart"
if MSYS2_ARG_CONV_EXCL='*' docker exec -i "$APP" python - <<'PY'
import os

from sqlalchemy import create_engine, text

engine = create_engine(os.environ["DATABASE_URL"])
with engine.connect() as conn:
    challenges = conn.execute(text("SELECT COUNT(*) FROM challenges")).scalar_one()
    users = conn.execute(text("SELECT COUNT(*) FROM users")).scalar_one()

if challenges < 1 or users < 2:
    raise SystemExit(f"unexpected counts: challenges={challenges} users={users}")
print(f"PASS  local DB still has {challenges} challenge(s) and {users} user(s) after restart")
PY
then
  :
else
  echo "FAIL  local DB data did not survive the app restart" >&2
  exit 1
fi
docker stop "$DB" >/dev/null
sleep 35
health_code=$(curl -sS -o "$ART/health-503-body.txt" -w '%{http_code}' \
  --max-time 20 "${BASE_URL}/healthz" || true)
if [ "$health_code" = "503" ]; then
  echo "PASS  /healthz returned 503 while MySQL was stopped"
else
  echo "FAIL  /healthz returned '${health_code}' while MySQL was stopped" >&2
  cat "$ART/health-503-body.txt" >&2 || true
  exit 1
fi

echo
echo "ALL STANDALONE RENDER CHECKS PASSED"
