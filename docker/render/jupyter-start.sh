#!/bin/bash
# JupyterLab start-up inside the combined Render image.
#
# Runs as UID 1000 (jovyan) on 127.0.0.1:8888. Authentication is never
# disabled: JUPYTER_TOKEN is mandatory (checked again here), and an optional
# JUPYTER_PASSWORD_HASH adds password login. Nothing worth protecting is
# reachable without one of them, because nginx only forwards traffic to it.
set -euo pipefail

log() { printf '[jupyter] %s\n' "$*" >&2; }

[ -n "${JUPYTER_TOKEN:-}" ] || { log "FATAL: JUPYTER_TOKEN is not set"; exit 1; }

ROOT_DIR="${JUPYTER_ROOT_DIR:-/home/jovyan/work}"
PORT="${JUPYTER_PORT:-8888}"

mkdir -p "$ROOT_DIR"
if [ ! -w "$ROOT_DIR" ]; then
    log "FATAL: ${ROOT_DIR} is not writable by UID $(id -u)"
    exit 1
fi

log "starting JupyterLab on 127.0.0.1:${PORT} with root_dir=${ROOT_DIR}"

# The token comes from the JUPYTER_TOKEN environment variable that
# jupyter_server reads itself, so it is never placed on the command line
# (and therefore never shows up in `ps` output or process listings).
exec /opt/jupyter/venv/bin/jupyter-lab \
    --no-browser \
    --ServerApp.ip=127.0.0.1 \
    --ServerApp.port="$PORT" \
    --ServerApp.root_dir="$ROOT_DIR" \
    --ServerApp.base_url=/ \
    --ServerApp.open_browser=False \
    --ServerApp.password="${JUPYTER_PASSWORD_HASH:-}" \
    --ServerApp.log_level=INFO \
    --ServerApp.terminals_enabled=True
