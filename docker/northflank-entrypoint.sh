#!/bin/bash
# Northflank startup wrapper for CTFd 3.8.9 + TiDB.
#
# Order matters:
#   1. Wait until the TiDB server is reachable (CTFd's own ping.py loops
#      forever instead of crash-looping the container).
#   2. Create the schema from the models if needed and stamp the Alembic head.
#      This is a no-op once `alembic_version` is populated.
#   3. Hand over to the stock CTFd entrypoint, which re-checks the DB, runs
#      `flask db upgrade` (now a no-op), and starts gunicorn on 0.0.0.0:8000.
#
# Escape hatch: set SKIP_BOOTSTRAP=true to skip step 2 (e.g. an emergency
# restart when you have already verified the schema/stamp manually).
set -euo pipefail

cd /opt/CTFd

echo "[northflank] waiting for TiDB to accept connections"
python ping.py

if [ "${SKIP_BOOTSTRAP:-false}" != "true" ]; then
    echo "[northflank] ensuring the CTFd schema is at the expected Alembic head"
    python /opt/ctfd-bootstrap/bootstrap.py
else
    echo "[northflank] SKIP_BOOTSTRAP=true -> skipping schema bootstrap"
fi

echo "[northflank] handing over to the stock CTFd entrypoint"
exec /opt/CTFd/docker-entrypoint.sh
