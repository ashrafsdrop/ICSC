# Standalone CTFd 3.8.9 on Render + TiDB Cloud Serverless

This is the active Render deployment. It serves **CTFd 3.8.9 at `/`** from one
Render Web Service and connects to the existing **TiDB Cloud Serverless**
database over verified TLS. There is no JupyterLab, nginx, supervisor, Redis,
PostgreSQL or persistent Render disk.

The older combined JupyterLab + CTFd image is retained in
[`Dockerfile.render`](../Dockerfile.render) and `docker/render/` for reference;
it is not used by [`render.yaml`](../render.yaml). The Northflank deployment
(`Dockerfile`, `docker-compose.yml`, `docker/northflank-entrypoint.sh`) is
unchanged.

## Architecture

```text
Internet
  │  HTTPS (TLS terminated by Render's edge)
  ▼
Render Web Service
  │  gunicorn (PID 1) on 0.0.0.0:$PORT
  │  CTFd 3.8.9 + /healthz wrapper
  │  /tmp/ctfd/{uploads,logs}  (ephemeral)
  ▼
TiDB Cloud Serverless (MySQL protocol, pinned CA)
```

- **One process tree.** The entrypoint waits for the database, bootstraps the
  schema if needed, runs `flask db upgrade`, then `exec`s gunicorn. Gunicorn is
  PID 1, so Render's SIGTERM reaches it directly for a graceful shutdown.
- **Root URL only.** `APPLICATION_ROOT` is not set. CTFd routes, static assets,
  login/registration, the REST API and downloads all live under `/`.
- **No reverse proxy inside the container.** Render's edge is the only proxy.
  CTFd trusts exactly one `X-Forwarded-*` layer for client IP, scheme and host.
- **No disk.** The database is external and persistent. Uploads and logs are
  deliberately ephemeral and disappear on restart/redeploy/spin-down.

## Dockerfile

Render must build [`Dockerfile.render-ctfd`](../Dockerfile.render-ctfd):

```text
Runtime:        Docker
Branch:         main
Dockerfile:     ./Dockerfile.render-ctfd
Build context:  .
Health check:   /healthz
Disk:           none
```

The base is pinned to `ctfd/ctfd:3.8.9` **and** a digest. The image copies:

| Path | Purpose |
|---|---|
| `/opt/ctfd-ca/tidb-ca.pem` | Pinned ISRG Root X1 CA for TiDB TLS |
| `/opt/ctfd-bootstrap/bootstrap.py` | Idempotent TiDB schema bootstrap |
| `/usr/local/bin/ctfd-render-entrypoint.sh` | Validate env, create dirs, bootstrap, exec gunicorn |
| `/opt/render-ctfd/render_wsgi.py` | CTFd WSGI app plus `/healthz` |
| `/opt/render-ctfd/healthcheck.py` | Docker `HEALTHCHECK` against `/healthz` |

No `apt-get`, `pip install`, JupyterLab, nginx or supervisor is used. The image
runs as the base image's unprivileged UID 1001.

## Render dashboard settings

If you create the service manually instead of using the Blueprint:

| Setting | Value |
|---|---|
| Service type | Web Service |
| Runtime | Docker |
| Branch | `main` |
| Dockerfile path | `Dockerfile.render-ctfd` |
| Docker build context | `.` (repository root) |
| Health check path | `/healthz` |
| Persistent disk | **None** |
| Redis / PostgreSQL | **None** |
| Plan | Free is enough to start; Starter avoids spin-down |
| Auto-deploy | On (or manual, as preferred) |
| Port | Do **not** set `PORT`; Render injects it |

`render.yaml` sets `plan: free` so the Blueprint can be created without a paid
add-on. Free web services spin down after inactivity, so the first request
after a quiet period is slow. Use `plan: starter` for a live event if that is
not acceptable.

## Required environment variables

| Variable | Required | Value / notes |
|---|---|---|
| `SECRET_KEY` | Yes | Long random Flask session key. `render.yaml` uses `generateValue: true`. Rotating it logs everyone out; it does not affect the database. |
| `DATABASE_URL` | Yes | Existing TiDB URL. Must be `mysql+pymysql://...` and include `ssl_ca=/opt/ctfd-ca/tidb-ca.pem`. Store as a secret (`sync: false`). |
| `TRUSTED_HOSTS` | Yes | Comma-separated Host allow-list. `render.yaml` uses `localhost,127.0.0.1`; the entrypoint appends `RENDER_EXTERNAL_HOSTNAME` automatically. Add any custom domain explicitly. Wildcards are rejected. |
| `WORKERS` | No | Default `1`. Keep 1 for 20–30 participants and 512 MB. |
| `WORKER_CLASS` | No | Default `gevent`. |
| `REVERSE_PROXY` | No | Default `1,1,1,0,0` (`x_for,x_proto,x_host,x_port,x_prefix`). Trusts one Render edge layer for IP, HTTPS scheme and host; does not trust forwarded port or prefix. |
| `SAFE_MODE` | No | Default `true`. Disables CTFd debug/unsafe features. |
| `UPLOAD_FOLDER` | No | Default `/tmp/ctfd/uploads`; created at startup. |
| `LOG_FOLDER` | No | Default `/tmp/ctfd/logs`; created at startup. |
| `PORT` | Render-injected | Never set this manually and never hardcode 10000. The entrypoint binds `0.0.0.0:${PORT}`. |

Optional escape hatches (not set on Render):

- `SKIP_DB_PING=true` — skip the database wait loop.
- `SKIP_BOOTSTRAP=true` — skip the schema bootstrap after verifying the Alembic
  stamp manually.
- `ALLOW_INSECURE_DB=true` — **test only.** Allows a MySQL URL without
  `ssl_ca` for the throwaway local MySQL suite. Never use it on Render.

## TiDB TLS and schema bootstrap

`DATABASE_URL` keeps the existing format:

```text
mysql+pymysql://<USER>.root:<PASSWORD>@<HOST>:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem&charset=utf8mb4
```

The entrypoint fails closed if the URL is not `mysql+pymysql://`, lacks
`ssl_ca`, or points at a missing CA file. PyMySQL therefore verifies the TiDB
server certificate against the pinned CA. The CA is public, not a secret.

`scripts/bootstrap-tidb.py` is unchanged. It checks `alembic_version`; if the
database is already initialised it does nothing. On a fresh TiDB database it
creates the schema from the SQLAlchemy models and stamps the Alembic head, which
avoids replaying the `*_ibfk_*` migrations that TiDB cannot apply. `flask db
upgrade` then runs as a no-op. The production TiDB database is not reinitialised
or dropped.

## Health checks

`/healthz` is served by `render_wsgi.py`:

- **200 `OK`** when CTFd's cached database check and cache check succeed.
- **503 `ERR`** when either check fails or raises.
- It returns no configuration, credentials, stack traces or database details.
- It uses CTFd's `timed_lru_cache` (30 seconds), so a Render probe does not open
  a fresh database connection on every request.
- If gunicorn is not responding, the request fails at the connection level, so
  Render never sees a false healthy response.

CTFd's own `/healthcheck` remains available and returns 200/500. Render is
configured for `/healthz` because it uses the required 503 status.

The Docker `HEALTHCHECK` uses the same endpoint on `127.0.0.1:${PORT}`. The
entrypoint always adds `127.0.0.1` to `TRUSTED_HOSTS` for that probe.

## No persistent disk

No Render disk is required or configured.

| Path | Contents | Persistent |
|---|---|---|
| TiDB Cloud | Users, challenges, flags, solves, config | Yes |
| `/tmp/ctfd/uploads` | CTFd challenge attachments | No |
| `/tmp/ctfd/logs` | CTFd login/registration/submission logs | No |
| `/opt/CTFd/.data` | CTFd filesystem cache | No |

This is intentional: challenge artifacts should be linked from Google Drive (or
another external store), as in the Northflank deployment. Do not claim that
database persistence also preserves local files. A restart, redeploy or Free
spin-down loses uploads and logs.

## Resource use

The target is 20–30 participants. Defaults are deliberately conservative:

- one gevent gunicorn worker;
- no Redis, nginx, supervisor, JupyterLab or sidecar processes;
- no build-time package installation beyond the pinned CTFd base image;
- filesystem cache under `/opt/CTFd/.data` (ephemeral).

The local integration suite runs the app under a 512 MB Docker memory limit and
records actual usage. In the verified runs, memory was **108–138 MiB / 512 MiB**
after the full integration suite plus 60 requests from 30 concurrent clients.
512 MB is not a guarantee for every CTFd configuration; measure again if you add
plugins, large uploads or more workers.

## Verified locally

| Check | Result |
|---|---|
| `docker build -f Dockerfile.render-ctfd` | Passed |
| Startup validation (missing/wildcard/bad TLS/PORT cases) | Passed |
| Root URL, `/setup`, login, registration, static assets | Passed |
| Challenge/flag API, player submission and scoreboard | Passed |
| Upload + download through `/tmp/ctfd/uploads` | Passed |
| `/healthz` 200 ready, 503 with MySQL stopped | Passed |
| Graceful SIGTERM to gunicorn (PID 1) | Exit 0 in 1–2 s |
| No nginx/supervisor/Jupyter/Redis/PostgreSQL processes | Passed |
| No container mounts / no persistent disk | Passed |
| 60 requests, 30 concurrent clients, 512 MB limit | Passed |
| Local DB data survives an app restart | Passed (challenge + users retained) |
| TiDB Cloud Serverless read-only TLS check | Passed (wrong CA rejected) |

## Local build and tests

```bash
docker build -f Dockerfile.render-ctfd -t icsc-ctfd:test .

# Fast deployment audit: env validation, PORT, image contents, no extra services.
bash tests/audit-ctfd.sh

# Full local integration: throwaway MySQL 8.4, root URL, setup, login,
# registration, API, upload/download, health, SIGTERM, memory.
bash tests/run-local-ctfd.sh
```

The local suite uses a disposable MySQL container and sets
`ALLOW_INSECURE_DB=true` only for that container. It never points at production
TiDB. Production TLS is checked read-only with:

```bash
docker run --rm --entrypoint python --env-file .env \
  -v "$PWD/tests:/tests:ro" icsc-ctfd:test /tests/tidb-tls-check.py
```

That script performs `SELECT 1`/`SELECT VERSION()` and a wrong-CA negative
control only; it does not write to TiDB.

## Limitations

- **Free plan spin-down.** Render Free web services sleep after inactivity; the
  next request pays a cold start. Use Starter for a live event.
- **Ephemeral uploads/logs.** Do not upload challenge files through CTFd unless
  losing them on redeploy is acceptable. Use external links.
- **One worker.** This is intentional for a small event. More workers require
  more memory and are not necessary for 20–30 participants.
- **No Redis.** CTFd uses its filesystem cache, which is ephemeral. That is fine
  for a single instance; do not run multiple app instances without shared cache
  and session considerations.
- **Health cache.** A database failure can take up to ~30 seconds to appear as
  `/healthz` 503 because CTFd caches the health checks. Render's own probe still
  catches a dead gunicorn immediately.
- **Custom domains.** The entrypoint appends only Render's
  `RENDER_EXTERNAL_HOSTNAME`. Add every custom domain to `TRUSTED_HOSTS`.
- **No automatic production migration test.** The bootstrap and migration path
  is tested against a throwaway MySQL 8.4 instance. The production TiDB check is
  read-only by design; do not run destructive tests against it.
