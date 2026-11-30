#!/usr/bin/env bash
# stop.sh - stop CTFd. Uploads/logs on the ctfd-data volume and TiDB data survive.
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose down
echo "CTFd stopped. Named volume 'ctfd-data' and the TiDB database are intact."
echo "Verify with: docker volume inspect ctfd-data"
