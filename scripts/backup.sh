#!/usr/bin/env bash
# backup.sh - TiDB logical dump + optional uploads archive + sha256 manifest.
#
# Produces in backups/:
#   ctfd-<ts>-db.sql          mysqldump --databases (schema + data)
#   ctfd-<ts>-uploads.tar.gz  contents of /data/uploads (local stack only)
#   ctfd-<ts>.meta.json       sizes + sha256 + source host/db (no password)
#
# Retention: keeps the 7 newest ctfd-<ts> sets.
# Requires Docker. Nothing (mysqldump, tar) needs to be installed on the host.
# On Windows use scripts/backup.ps1 instead of this script.
#
# Northflank has no uploads volume (challenge files live on Google Drive), so
# use SKIP_UPLOADS=1 there to produce a database-only set:
#   SKIP_UPLOADS=1 bash scripts/backup.sh
set -euo pipefail
SKIP_UPLOADS="${SKIP_UPLOADS:-0}"
cd "$(dirname "$0")/.."

fail() { echo "ERROR: $*" >&2; exit 1; }

[ -f .env ] || fail ".env not found. Run scripts/start.sh first."
line=$(grep -E '^[[:space:]]*DATABASE_URL=' .env | head -n 1 || true)
[ -n "$line" ] || fail "DATABASE_URL missing from .env"
url=${line#*=}
url=${url%\"}; url=${url#\"}; url=${url%\'}; url=${url#\'}
url=$(printf '%s' "$url" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

if [[ "$url" =~ ^mysql\+pymysql://([^:/@]+)(:([^@]*))?@([^:/?]+)(:([0-9]+))?/([^?]+) ]]; then
  DB_USER="${BASH_REMATCH[1]}"
  DB_PASS="${BASH_REMATCH[3]:-}"
  DB_HOST="${BASH_REMATCH[4]}"
  DB_PORT="${BASH_REMATCH[6]:-4000}"
  DB_NAME="${BASH_REMATCH[7]}"
else
  fail "Cannot parse DATABASE_URL. Expected mysql+pymysql://user:pass@host:port/db?..."
fi
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || fail "Unsafe database name '$DB_NAME'"

CA_FILE="$(pwd)/config/tidb-ca.pem"
[ -f "$CA_FILE" ] || fail "missing config/tidb-ca.pem"
mkdir -p backups
BACKUP_DIR="$(cd backups && pwd)"

command -v docker >/dev/null 2>&1 || fail "docker not found on PATH"
docker info >/dev/null 2>&1 || fail "Docker daemon is not running"

ts=$(date +%Y%m%d-%H%M%S)
DB_ON_DISK="ctfd-${ts}-db.sql"
UPL_ON_DISK="ctfd-${ts}-uploads.tar.gz"
META_ON_DISK="ctfd-${ts}.meta.json"

CFG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ctfd-backup.XXXXXX")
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

echo "[1/4] Dumping TiDB database '$DB_NAME' at $DB_HOST:$DB_PORT"
docker run --rm \
  -v "$CFG_DIR:/cfg:ro" \
  -v "$BACKUP_DIR:/backup" \
  -v "$CA_FILE:/ca.pem:ro" \
  -e "DB_NAME=$DB_NAME" -e "OUT_FILE=$DB_ON_DISK" \
  mysql:8.0 \
  sh -c 'mysqldump --defaults-extra-file=/cfg/client.cnf --single-transaction --skip-lock-tables --set-gtid-purged=OFF --no-tablespaces --column-statistics=0 --hex-blob --skip-triggers --default-character-set=utf8mb4 --databases "$DB_NAME" > "/backup/$OUT_FILE"'

[ -s "$BACKUP_DIR/$DB_ON_DISK" ] || fail "mysqldump produced an empty file"

echo "[2/4] Archiving uploads from volume ctfd-data"
if [ "$SKIP_UPLOADS" = "1" ]; then
  echo "      Skipped (SKIP_UPLOADS=1): database-only backup, as on Northflank."
else
  docker run --rm \
    -v "ctfd-data:/data" \
    -v "$BACKUP_DIR:/backup" \
    -e "OUT_FILE=$UPL_ON_DISK" \
    --entrypoint sh ctfd/ctfd:3.8.9 \
    -c 'mkdir -p /data/uploads && tar -czf "/backup/$OUT_FILE" -C /data uploads'

  [ -s "$BACKUP_DIR/$UPL_ON_DISK" ] || fail "uploads archive failed"
fi

echo "[3/4] Writing sha256 manifest"
size_of() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1"; }
if command -v sha256sum >/dev/null 2>&1; then
  DB_SHA=$(sha256sum "$BACKUP_DIR/$DB_ON_DISK" | awk '{print toupper($1)}')
else
  DB_SHA=$(openssl dgst -sha256 "$BACKUP_DIR/$DB_ON_DISK" | awk '{print toupper($NF)}')
fi

if [ "$SKIP_UPLOADS" = "1" ]; then
  UPL_FILE_JSON=null
  UPL_SHA_JSON=null
  UPL_SIZE=0
else
  if command -v sha256sum >/dev/null 2>&1; then
    UPL_SHA=$(sha256sum "$BACKUP_DIR/$UPL_ON_DISK" | awk '{print toupper($1)}')
  else
    UPL_SHA=$(openssl dgst -sha256 "$BACKUP_DIR/$UPL_ON_DISK" | awk '{print toupper($NF)}')
  fi
  UPL_FILE_JSON="\"$UPL_ON_DISK\""
  UPL_SHA_JSON="\"$UPL_SHA\""
  UPL_SIZE=$(size_of "$BACKUP_DIR/$UPL_ON_DISK")
fi

cat > "$BACKUP_DIR/$META_ON_DISK" <<M
{
  "ts": "$ts",
  "created_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "engine": "TiDB Cloud Serverless (MySQL protocol)",
  "db_host": "$DB_HOST",
  "db_port": "$DB_PORT",
  "db_name": "$DB_NAME",
  "db_file": "$DB_ON_DISK",
  "uploads_file": $UPL_FILE_JSON,
  "db_sha256": "$DB_SHA",
  "upl_sha256": $UPL_SHA_JSON,
  "db_size_bytes": $(size_of "$BACKUP_DIR/$DB_ON_DISK"),
  "upl_size_bytes": $UPL_SIZE,
  "dump_tool": "mysqldump (mysql:8.0 container)"
}
M

echo "[4/4] Retention: keeping the 7 newest sets"
for old in $(ls -1t backups/ctfd-*-db.sql 2>/dev/null | tail -n +8); do
  base=${old##*/}; base=${base#ctfd-}; base=${base%-db.sql}
  rm -f "backups/ctfd-${base}-db.sql" "backups/ctfd-${base}-uploads.tar.gz" "backups/ctfd-${base}.meta.json"
done

echo "OK: backup set $ts"
echo "  DB      : $BACKUP_DIR/$DB_ON_DISK ($(size_of "$BACKUP_DIR/$DB_ON_DISK") bytes, sha256 ${DB_SHA:0:16}...)"
if [ "$SKIP_UPLOADS" = "1" ]; then
  echo "  Uploads : skipped (SKIP_UPLOADS=1)"
else
  echo "  Uploads : $BACKUP_DIR/$UPL_ON_DISK ($UPL_SIZE bytes, sha256 ${UPL_SHA:0:16}...)"
fi
echo "  Manifest: $BACKUP_DIR/$META_ON_DISK"
echo ""
echo "Copy backups/ to encrypted offline storage, then delete local copies."
echo "Restore with: scripts/restore.sh $ts"
