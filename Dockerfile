# syntax=docker/dockerfile:1
#
# Northflank deployment image for CTFd 3.8.9 + TiDB Cloud Serverless.
#
# Build context: this directory (the repository root).
#   docker build -t ctfd-tidb .
#
# What this adds to the official image:
#   1. The pinned TiDB root CA at /opt/ctfd-ca/tidb-ca.pem (public cert).
#   2. The idempotent TiDB schema bootstrap at /opt/ctfd-bootstrap/bootstrap.py.
#   3. An entrypoint wrapper that waits for TiDB, bootstraps the schema once,
#      then execs CTFd's original entrypoint (`flask db upgrade` + gunicorn).
#
# No database container, no Redis, no persistent volume: uploads and logs are
# ephemeral by design. Challenge artifacts live on Google Drive and web
# challenges live on Vercel (see docs/northflank.md).

FROM ctfd/ctfd:3.8.9

# 1) Public root CA for TLS verification of the TiDB endpoint (ISRG Root X1).
#    Readable by UID 1001; not executable.
COPY config/tidb-ca.pem /opt/ctfd-ca/tidb-ca.pem

# 2) Schema bootstrap (db.create_all + Alembic stamp). TiDB cannot replay
#    CTFd's legacy `*_ibfk_*` migrations, so this replaces the initial replay.
COPY scripts/bootstrap-tidb.py /opt/ctfd-bootstrap/bootstrap.py

# 3) Startup wrapper and a container-local health check.
COPY docker/northflank-entrypoint.sh /usr/local/bin/ctfd-entrypoint.sh
COPY docker/healthcheck.py /opt/ctfd-healthcheck/healthcheck.py
COPY themes/ICSC-theme /opt/CTFd/CTFd/themes/ICSC-theme
COPY themes/ICSC-theme/templates/base.html /opt/CTFd/CTFd/themes/core/templates/base.html
COPY themes/ICSC-theme/templates/page.html /opt/CTFd/CTFd/themes/core/templates/page.html

USER root
RUN chmod 0755 /usr/local/bin/ctfd-entrypoint.sh /opt/ctfd-bootstrap/bootstrap.py /opt/ctfd-healthcheck/healthcheck.py \
    && chmod 0644 /opt/ctfd-ca/tidb-ca.pem
USER 1001

# Safe defaults. SECRET_KEY, DATABASE_URL and TRUSTED_HOSTS are supplied at
# runtime (Northflank secrets/environment), never baked into the image.
ENV WORKERS=1 \
    REVERSE_PROXY=true \
    PYTHONUNBUFFERED=1

EXPOSE 8000

# Northflank also has its own health check; this keeps Docker/K8s-style
# runtimes honest too. The script talks to 127.0.0.1 so the Host header is
# trusted without relying on the platform probe's internal Host.
HEALTHCHECK --interval=30s --timeout=5s --start-period=120s --retries=3 \
    CMD ["python", "/opt/ctfd-healthcheck/healthcheck.py"]

ENTRYPOINT ["/usr/local/bin/ctfd-entrypoint.sh"]
