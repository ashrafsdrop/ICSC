#!/usr/bin/env bash
# restore.sh - restore a backup set created by scripts/backup.sh.
#
# Usage:
#   scripts/restore.sh                 # newest set in backups/
#   scripts/restore.sh 20261201-101500
#   SKIP_UPLOADS=1 bash scripts/restore.sh   # database-only, keep local service control
#   REMOTE=1 bash scripts/restore.sh         # database-only, skip local compose
#                                            # start/stop (Northflank production DB)
#
# Safety: takes a pre-restore dump first and aborts if it fails. The current
# database is dropped and recreated, so do not write to CTFd while this runs.
set -euo pipefail
SKIP_UPLOADS="${SKIP_UPLOADS:-0}"
REMOTE="${REMOTE:-0}"
[ "$REMOTE" = "1" ] && SKIP_UPLOADS=1
cd "$(dirname "$0")/.."

fail() { echo "ERROR: $*" >&2; exit 1; }
[ -f .env ] || fail ".env not found."
line=$(grep -E '^[[:space:]]*DATABASE_URL=' .env | head -n 1 || true)
[ -n "$line" ] || fail "DATABASE_URL missing from .env"
url=${line#*=}
url=${url%\"}; url=${url#\"}; url=${url%\'}; url=${url#\'}
url=$(printf '%s' "$url" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
if [[ "$url" =~ ^mysql\+pymysql://([^:/@]+)(:([^@]*))?@([^:/?]+)(:([0-9]+))?/([^?]+) ]]; then
  DB_USER="${BASH_REMATCH[1]}"; DB_PASS="${BASH_REMATCH[3]:-}"
  DB_HOST="${BASH_REMATCH[4]}"; DB_PORT="${BASH_REMATCH[6]:-4000}"; DB_NAME="${BASH_REMATCH[7]}"
else
  fail "Cannot parse DATABASE_URL."
fi
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || fail "Unsafe database name '$DB_NAME'"

[ -d backups ] || fail "backups/ not found. Run scripts/backup.sh first."
BACKUP_DIR="$(cd backups && pwd)"

set_id="${1:-}"
if [ -z "$set_id" ]; then
  latest=$(ls -1t backups/ctfd-*-db.sql 2>/dev/null | head -n 1 || true)
  [ -n "$latest" ] || fail "no backup sets found in backups/"
  base=${latest##*/}; set_id=${base#ctfd-}; set_id=${set_id%-db.sql}
  echo "Restoring newest set: $set_id"
fi

DB_ON_DISK="ctfd-${set_id}-db.sql"
UPL_ON_DISK="ctfd-${set_id}-uploads.tar.gz"
META_ON_DISK="ctfd-${set_id}.meta.json"
[ -f "$BACKUP_DIR/$DB_ON_DISK" ] || fail "backup set $set_id is missing $DB_ON_DISK"

RESTORE_UPLOADS=1
[ "$SKIP_UPLOADS" = "1" ] && RESTORE_UPLOADS=0
if [ -f "$BACKUP_DIR/$META_ON_DISK" ] && grep -q '"uploads_file"[[:space:]]*:[[:space:]]*null' "$BACKUP_DIR/$META_ON_DISK"; then
  echo "This set is database-only; uploads will be skipped."
  RESTORE_UPLOADS=0
fi
if [ "$RESTORE_UPLOADS" = "1" ] && [ ! -f "$BACKUP_DIR/$UPL_ON_DISK" ]; then
  fail "backup set $set_id is incomplete (missing uploads.tar.gz). Use SKIP_UPLOADS=1 for a database-only restore."
fi

if [ -f "$BACKUP_DIR/$META_ON_DISK" ]; then
  exp_db=$(sed -n 's/.*"db_sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BACKUP_DIR/$META_ON_DISK" | head -n 1)
  exp_upl=$(sed -n 's/.*"upl_sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BACKUP_DIR/$META_ON_DISK" | head -n 1)
  hash_file() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print toupper($1)}';
    else openssl dgst -sha256 "$1" | awk '{print toupper($NF)}'; fi
  }
  upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
  act_db=$(hash_file "$BACKUP_DIR/$DB_ON_DISK")
  [ -z "$exp_db" ]  || [ "$(upper "$exp_db")" = "$act_db" ]  || fail "database dump sha256 mismatch - refusing to restore"
  if [ "$RESTORE_UPLOADS" = "1" ]; then
    act_upl=$(hash_file "$BACKUP_DIR/$UPL_ON_DISK")
    [ -z "$exp_upl" ] || [ "$(upper "$exp_upl")" = "$act_upl" ] || fail "uploads archive sha256 mismatch - refusing to restore"
  fi
  echo "Integrity checks passed (sha256 matches manifest)."
else
  echo "WARNING: no .meta.json for this set; skipping sha256 verification." >&2
fi

command -v docker >/dev/null 2>&1 || fail "docker not found on PATH"
docker info >/dev/null 2>&1 || fail "Docker daemon is not running."
CA_FILE="$(pwd)/config/tidb-ca.pem"
[ -f "$CA_FILE" ] || fail "missing config/tidb-ca.pem"

CFG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ctfd-restore.XXXXXX")
cleanup() { rm -rf "$CFG_DIR"; }
trap cleanup EXIT
cat > "$CFG_DIR/client.cnf" <<EOF
[client]
host=$DB_HOST
port=$DB_PORT
protocol=TCP
user=$DB_USER
password=$DB_PASS
ssl-ca=/ca.pem
ssl-mode=VERIFY_IDENTITY
default-character-set=utf8mb4
EOF
chmod 600 "$CFG_DIR/client.cnf"

ts=$(date +%Y%m%d-%H%M%S)
pre_name="pre-restore-${ts}-db.sql"
total=3
[ "$REMOTE" = "1" ] || total=$((total + 2))
[ "$RESTORE_UPLOADS" = "1" ] && total=$((total + 1))
step=1

echo "[$step/$total] Safety dump of current database -> backups/$pre_name"
docker run --rm \
  -v "$CFG_DIR:/cfg:ro" -v "$BACKUP_DIR:/backup" -v "$CA_FILE:/ca.pem:ro" \
  -e "DB_NAME=$DB_NAME" -e "OUT_FILE=$pre_name" \
  mysql:8.0 \
  sh -c 'mysqldump --defaults-extra-file=/cfg/client.cnf --single-transaction --skip-lock-tables --set-gtid-purged=OFF --no-tablespaces --column-statistics=0 --hex-blob --skip-triggers --default-character-set=utf8mb4 --databases "$DB_NAME" > "/backup/$OUT_FILE"'
[ -s "$BACKUP_DIR/$pre_name" ] || fail "pre-restore safety dump failed. Aborting without touching the database."
step=$((step + 1))

if [ "$REMOTE" != "1" ]; then
  echo "[$step/$total] Stopping CTFd"
  docker compose stop ctfd
  step=$((step + 1))
else
  echo "      Remote mode: pause the Northflank service before the drop if it is live."
fi

echo "[$step/$total] Recreating database '$DB_NAME' (empty, utf8mb4)"
docker run --rm -v "$CFG_DIR:/cfg:ro" -e "DB_NAME=$DB_NAME" mysql:8.0 \
  sh -c 'mysql --defaults-extra-file=/cfg/client.cnf -e "DROP DATABASE IF EXISTS $DB_NAME; CREATE DATABASE $DB_NAME CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"'
step=$((step + 1))

echo "[$step/$total] Importing dump $DB_ON_DISK"
docker run --rm -v "$CFG_DIR:/cfg:ro" -v "$BACKUP_DIR:/backup" -e "IN_FILE=$DB_ON_DISK" mysql:8.0 \
  sh -c 'mysql --defaults-extra-file=/cfg/client.cnf < "/backup/$IN_FILE"'
step=$((step + 1))

head=$(docker run --rm -v "$CFG_DIR:/cfg:ro" -e "DB_NAME=$DB_NAME" mysql:8.0 \
  sh -c 'mysql --defaults-extra-file=/cfg/client.cnf -N -D "$DB_NAME" -e "SELECT version_num FROM alembic_version"' | head -n 1)
echo "      Alembic revision now: ${head:-<none>}"

if [ "$RESTORE_UPLOADS" = "1" ]; then
  echo "[$step/$total] Restoring uploads"
  docker run --rm -v "ctfd-data:/data" -v "$BACKUP_DIR:/backup" -e "IN_FILE=$UPL_ON_DISK" \
    --entrypoint sh ctfd/ctfd:3.8.9 \
    -c 'rm -rf /data/uploads && mkdir -p /data && tar -xzf "/backup/$IN_FILE" -C /data'
  step=$((step + 1))
else
  echo "      Uploads skipped (database-only restore)."
fi

if [ "$REMOTE" = "1" ]; then
  echo "DATABASE RESTORED (remote mode). Uploads were skipped."
  echo "Resume/redeploy the Northflank service, then verify /healthcheck and admin login."
else
  echo "[$step/$total] Starting CTFd"
  docker compose up -d
  ok=0
  for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null http://127.0.0.1:8000/healthcheck 2>/dev/null; then ok=1; break; fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    echo "Restore completed but /healthcheck did not return 200. Logs:" >&2
    docker compose logs --tail=100 ctfd || true
    fail "restore finished but the application is unhealthy. Do not treat this as success."
  fi

  if [ "$RESTORE_UPLOADS" = "1" ]; then
    echo "RESTORE OK: database and uploads restored; /healthcheck is green."
  else
    echo "RESTORE OK: database restored (uploads skipped); /healthcheck is green."
  fi
fi
echo "Safety dump from before the restore: backups/$pre_name"
if [ -n "$head" ] && [ "$head" != "48d8250d19bd" ]; then
  echo "NOTE: expected Alembic head 48d8250d19bd for CTFd 3.8.9, found '$head'." >&2
fi
