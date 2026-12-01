# JupyterLab + CTFd on one Render Web Service (legacy)

> **Status:** this is the legacy combined image. The active
> [`render.yaml`](../render.yaml) now deploys standalone CTFd with
> [`Dockerfile.render-ctfd`](../Dockerfile.render-ctfd); see
> [render-ctfd.md](render-ctfd.md). The combined files remain for reference and
> can still be deployed manually with the settings below.

This document describes the **combined Render image**: one Render Web Service, one
public HTTPS domain, one exposed port, with

| Path | Application | Internal address |
|---|---|---|
| `/` | JupyterLab | `127.0.0.1:8888` |
| `/ctf/` | CTFd 3.8.9 | `127.0.0.1:8000` |
| `/healthz` | health aggregator | `127.0.0.1:9101` |

nginx listens on the Render-assigned `PORT` (default `10000`) and is the only
public listener. JupyterLab and CTFd bind to loopback inside the container.

The existing Northflank/Northflank-only files (`Dockerfile`,
`docker/northflank-entrypoint.sh`, `docker-compose.yml`) are untouched: Render
builds [`Dockerfile.render`](../Dockerfile.render) instead.

## Architecture

```text
                        HTTPS ── Render edge (TLS terminated there)
                                        │  Host: <service>.onrender.com
                                        ▼
                        ┌───────────────────────────────────────────┐
                        │ container (one instance)                  │
                        │                                           │
                        │  PID 1  /opt/render/entrypoint.sh         │
                        │           └── supervisord                 │
                        │                ├── nginx      0.0.0.0:$PORT (public)
                        │                ├── JupyterLab 127.0.0.1:8888
                        │                ├── CTFd       127.0.0.1:8000
                        │                ├── health     127.0.0.1:9101
                        │                └── failfast event listener │
                        │                                           │
                        │  /data  ← single Render persistent disk   │
                        │    ├── work/      JupyterLab root_dir     │
                        │    ├── uploads/   CTFd challenge files    │
                        │    ├── logs/      CTFd logs               │
                        │    └── jupyter/   JupyterLab settings/data│
                        └──────────────────┬────────────────────────┘
                                           │ TLS 4000, pinned CA
                                           ▼
                             TiDB Cloud Serverless (ctfd database)
```

- **TiDB stays the only relational datastore.** No SQLite, no PostgreSQL, no
  Redis, no database container.
- **One disk, one mount path.** Render allows a single disk per service, so
  `/data` holds both CTFd uploads/logs and the notebook working directory
  (`/data/work`, exposed as `/home/jovyan/work`).
- **Only nginx is reachable from outside the container.** `8000` and `8888` are
  bound to `127.0.0.1` and are not published in the Dockerfile or the compose
  test stack.

## Why this base image

`Dockerfile.render` starts from `ctfd/ctfd:3.8.9` (Debian 12, CPython 3.11).

CTFd 3.8.9 pins compiled dependencies (gevent, cffi, nh3, cmarkgfm, PyMySQL,
SQLAlchemy 1.4) built for CPython 3.11. Rebuilding that stack on another base
is the riskiest part of a combined image, so CTFd keeps the exact runtime it
ships with.

JupyterLab is installed in a **separate virtualenv** (`/opt/jupyter/venv`), so
`pip` can never upgrade or remove a package CTFd depends on, and vice versa.
That isolation is the reason both applications can live in one image safely.

### How JupyterLab was recreated

The previous container ran `jupyter-lab` from a conda install
(`/opt/conda/bin/jupyter-lab`, Python 3.12, Ubuntu 22.04, root) on
`/home/jovyan/work`. The combined image reproduces the parts that matter and
documents the rest:

| Aspect | Before | Now |
|---|---|---|
| Base OS | Ubuntu 22.04 | Debian 12 (CTFd's base) |
| Python for JupyterLab | 3.12 (conda) | 3.11 (venv at `/opt/jupyter/venv`) |
| Working directory | `/home/jovyan/work` | `/home/jovyan/work` → `/data/work` |
| User | root | `jovyan` (UID 1000) |
| Authentication | token/password | `JUPYTER_TOKEN` (required), optional `JUPYTER_PASSWORD_HASH` |
| Port | 10000 (public) | 8888 (loopback only) |

Preinstalled: JupyterLab 4.2.5, `ipykernel`, numpy, pandas, matplotlib, scipy-free
minimal set, requests, beautifulsoup4, pycryptodome. Add more with a new layer:

```dockerfile
RUN /opt/jupyter/venv/bin/pip install --no-cache-dir pwntools==4.13.1
```

Extensions and any packages that were installed ad hoc in the old conda
environment are **not** reproduced automatically; reinstall the ones you used.

## Is `/ctf/` fully supported by CTFd 3.8.9?

Yes, with the officially supported mechanism. This was investigated in the
CTFd 3.8.9 source rather than assumed:

- `CTFd/config.ini` has an `APPLICATION_ROOT` option, read from the environment
  when the ini value is empty (CTFd's `EnvInterpolation`). CTFd's own test suite
  contains `test_that_ctfd_can_be_deployed_in_subdir`.
- Flask builds URLs from the WSGI `SCRIPT_NAME`. CTFd applies `ProxyFix` when
  `REVERSE_PROXY` is set, and `ProxyFix` assigns `SCRIPT_NAME` from
  `X-Forwarded-Prefix`.
- CTFd's `CTFdRequest` prepends `script_root` to `request.path`, so redirects
  and internal links keep the prefix.

The working combination is therefore:

```nginx
location ^~ /ctf/ {
    proxy_pass http://127.0.0.1:8000/;          # strip /ctf before proxying
    proxy_set_header X-Forwarded-Prefix "/ctf";  # tell CTFd its mount point
}
```

with `APPLICATION_ROOT=/ctf` and `REVERSE_PROXY=1,1,1,0,1`
(`x_for, x_proto, x_host, x_port, x_prefix`).

Important details:

- **Strip the prefix in nginx, then re-declare it via `X-Forwarded-Prefix`.**
  Forwarding `/ctf/...` *and* setting `SCRIPT_NAME` produces the doubled-prefix
  bug reported in CTFd issue #2906.
- `SESSION_COOKIE_PATH` falls back to `APPLICATION_ROOT`, so CTFd's session
  cookie is scoped to `/ctf` (verified) and cannot collide with JupyterLab's
  cookies on `/`.
- `X-Forwarded-Port` is deliberately cleared: the public port is 443 at
  Render's edge, not nginx's `$server_port`.
- `/ctf` (no slash) is redirected to `/ctf/` so relative asset URLs resolve.
- `X-Forwarded-Prefix` is **not** sent to JupyterLab — it would treat it as a
  mount path.

Everything under the prefix works through the same rules: static assets, the
REST API, login/registration, uploads/downloads, the admin panel and plugins
(plugin routes are ordinary Flask routes and inherit `APPLICATION_ROOT`).

If you ever need to avoid the prefix entirely, the alternative is a second
Render service or a dedicated subdomain; that costs another service and was not
necessary here.

## Process management

`/opt/render/entrypoint.sh` is PID 1. It validates configuration, prepares
`/data`, renders `nginx.conf` for `$PORT`, runs `nginx -t`, then starts
supervisord as a child and forwards signals.

supervisord (`docker/render/supervisord.conf`) starts, restarts and stops:

| Program | User | Start | Stop |
|---|---|---|---|
| `ctfd` | 1001 | after DB ping + schema bootstrap + migrations | `TERM`, group, ≤15 s |
| `jupyter` | 1000 | — | `TERM`, group, ≤15 s |
| `health` | root | — | `TERM`, ≤5 s |
| `nginx` | root master | last | `QUIT`, ≤5 s |

`ctfd` and `jupyter` share priority 10, so they stop **in parallel**. Worst
case is nginx 5 s + health 5 s + max(ctfd, jupyter) 15 s = **25 s**, inside
Render's 45 s `maxShutdownDelaySeconds`. `tests/run-local.sh` measures a real
`docker stop` with a live kernel running and fails if it reaches 45 s.

- **Graceful shutdown:** `docker stop` / Render's SIGTERM reaches PID 1, which
  forwards `TERM` to supervisord; nginx stops accepting, gunicorn drains
  in-flight requests, JupyterLab shuts down cleanly. Exit code 0 (verified).
- **Fail-fast:** `docker/render/failfast.py` consumes supervisord's event
  stream. An unexpected child exit, a death before the child reached `RUNNING`
  (`PROCESS_STATE_BACKOFF`), or an exhausted restart budget (`FATAL`) makes it
  write `/tmp/gateway-fatal` and send `SIGUSR1` to PID 1. The entrypoint then
  exits **70**, so Render restarts the instance instead of serving a half-dead
  deployment behind a healthy-looking nginx (verified for both the `RUNNING`
  and startup/`BACKOFF` paths).
- **Health:** `/healthz` returns 200 only when supervisord reports `ctfd`,
  `jupyter`, `nginx` and `health` as `RUNNING` **and** CTFd's own
  `/healthcheck` (database + cache) and JupyterLab's `/login` answer 200.
  Anything else is 503 with a per-component JSON report.

`/opt/render/healthserver.py --check` is also the Docker `HEALTHCHECK`.

## Persistent storage

Render disks are **only available on paid compute plans** (Free web services
cannot attach one). TiDB is external, so the database survives regardless; the
disk only governs uploads, logs and notebooks.

| Path | Contents | Persistent |
|---|---|---|
| `/data/uploads` | CTFd challenge attachments | ✅ with disk |
| `/data/logs` | CTFd logs | ✅ with disk |
| `/data/work` | Notebooks (`/home/jovyan/work`) | ✅ with disk |
| `/data/jupyter/{config,data}` | JupyterLab settings, workspaces, installed extensions (`JUPYTER_CONFIG_DIR`/`JUPYTER_DATA_DIR`) | ✅ with disk |
| `/opt/CTFd/.data` | CTFd filesystem cache | ❌ disposable |
| `/tmp` | Jupyter runtime, gunicorn worker tmp | ❌ disposable |

- **Mount path: `/data`.** It is not on Render's disallowed list (`/`, `/opt`,
  `/home`, …).
- Recommended size: **1 GB** is plenty for a 20–30 person event (attachments
  and notebooks, not the database).
- Without a disk the container still works, but uploads and notebooks are lost
  on every restart/redeploy/spin-down — use Drive links for artifacts in that
  case, exactly as the Northflank deployment does.

Render mounts the disk as root; the entrypoint fixes ownership
(`uploads`/`logs` → UID 1001, `work`/`jupyter` → UID 1000) before starting
anything. It also creates every directory, so an empty fresh disk needs no
manual setup.

### Moving existing notebooks from the old service

The old JupyterLab service has **no disk**, so notebooks only exist in its
ephemeral container filesystem (and are lost on every deploy). To carry them
over:

1. While the old service is still running, download what you need from its
   file browser (right-click → *Download*) or archive it in a terminal:

   ```bash
   cd /home/jovyan/work && tar czf /tmp/work.tgz .
   ```

   then download `/tmp/work.tgz` through the JupyterLab file browser.
2. Deploy the new service, open `/`, and upload `work.tgz` (or the individual
   `.ipynb` files) into the file browser, then extract it in a terminal.
3. The entrypoint **never deletes anything** under `/data`:
   - It only seeds an *empty* `/data/work` from the image's
     `/home/jovyan/work`, and only if that is a real non-empty directory.
   - If such a real directory is found, it is moved to
     `/home/jovyan/work.image.<UTC timestamp>` rather than deleted, so nothing
     can be silently destroyed.
   - Somebody else's data is never overwritten: seeding happens only when
     `/data/work` is empty.

Any files still in the old container are lost the moment that service is
retired, so copy them first. Extensions installed ad hoc in the old conda
environment must be reinstalled (see above); the notebook files themselves are
plain `.ipynb`/`.py` and work unchanged.

## Environment variables

| Variable | Required | Purpose |
|---|---|---|
| `SECRET_KEY` | ✅ | CTFd session signing key. Random; rotating it logs everyone out. |
| `DATABASE_URL` | ✅ | TiDB Cloud: `mysql+pymysql://…:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem&charset=utf8mb4` |
| `JUPYTER_TOKEN` | ✅ | JupyterLab authentication token. The container refuses to start without it. |
| `JUPYTER_PASSWORD_HASH` | — | passlib hash for password login in addition to the token |
| `TRUSTED_HOSTS` | ✅ | Comma-separated allow-list, e.g. `render-vm-8sn1.onrender.com,localhost,127.0.0.1` (must include `127.0.0.1` for internal health checks) |
| `PORT` | — | Render sets it; default `10000` |
| `APPLICATION_ROOT` | default `/ctf` | CTFd mount point (must match nginx) |
| `REVERSE_PROXY` | default `1,1,1,0,1` | trust one proxy for forwarded headers + prefix |
| `WORKERS` | default `1` | gunicorn workers; 1 is intentional |
| `UPLOAD_FOLDER` / `LOG_FOLDER` | default `/data/...` | CTFd storage |
| `SAFE_MODE` | default `true` | disables CTFd debug mode |
| `SKIP_BOOTSTRAP` | — | emergency escape hatch; leave unset |

Generated example (never commit the values):

```bash
# CTFd secret
openssl rand -base64 48 | tr -d '\n'
# JupyterLab token
openssl rand -hex 24
# password hash (optional)
/opt/jupyter/venv/bin/python -c "from jupyter_server.auth import passwd; print(passwd())"
```

The TiDB CA is baked into the image at `/opt/ctfd-ca/tidb-ca.pem`; do not remove
`ssl_ca` from `DATABASE_URL`.

## Deploying on Render

The current service already runs JupyterLab. **Do not switch it over until the
combined image has been tested as a separate service.**

### Step 1 — push this repository

Render builds from Git. `Dockerfile.render` must be at the repository root and
`config/tidb-ca.pem` + `scripts/bootstrap-tidb.py` must keep their paths.

### Step 2 — create a parallel test service (recommended)

1. Render Dashboard → **New → Web Service** → connect this repository.
2. Runtime **Docker**, Dockerfile path `Dockerfile.render`, context `.`.
3. Instance type: **Starter (512 MB)** is the minimum that supports a disk;
   **Standard (2 GB)** is recommended (see *Memory*).
4. Add the disk: name `icsc-data`, mount path **`/data`**, size **1 GB**.
5. Health check path: **`/healthz`**.
6. Add the environment variables from the table above (`SECRET_KEY`,
   `DATABASE_URL`, `JUPYTER_TOKEN`, `TRUSTED_HOSTS` with the new hostname).
7. Deploy, open `https://<new-service>.onrender.com/` (JupyterLab) and
   `/ctf/` (CTFd). Run the checks in *Verification*.

Alternatively, the combined Blueprint used to live in `render.yaml`
(`plan: starter`, disk, health check, env vars with `sync: false`). The active
`render.yaml` now targets standalone CTFd, so create the combined service
manually with the settings above or restore the previous `render.yaml` from Git
history. A Blueprint creates a **new** service; it does not modify the existing
one.

### Step 3 — switch the existing service over

Either point the existing service at `Dockerfile.render` (Settings → Docker
file path) and add the disk/env vars, or move the domain: add
`render-vm-8sn1.onrender.com` as a custom domain on the tested service, then
retire the old one. Add the hostname to `TRUSTED_HOSTS` before serving it.

Because a disk disables zero-downtime deploys, expect a short restart window.

### Rollback

- Before switching, note the current deploy (Render keeps the previous two
  deploys; **Rollback** restores them).
- Keep the old service (or its Git commit) intact until the new one has been
  verified. Switching back is: redeploy the previous image/commit and re-attach
  the old disk/domain.
- `SECRET_KEY` changes log everyone out but do not touch the database.

## Local development and testing

```bash
# Build the image
docker build -f Dockerfile.render -t icsc-combined:test .

# Run it against TiDB (reads .env, which must contain DATABASE_URL)
docker run --rm -p 10000:10000 --env-file .env \
  -e JUPYTER_TOKEN=dev-token -e PORT=10000 \
  -v "$PWD/.data:/data" icsc-combined:test
```

Then open <http://127.0.0.1:10000/> and <http://127.0.0.1:10000/ctf/>.

Full automated suite (throwaway MySQL 8 — **never** touches TiDB data):

```bash
bash tests/run-local.sh
```

It builds the image, starts MySQL + the container, and verifies routing,
authentication, WebSockets, the CTFd prefix, uploads/downloads, submissions,
scoring, restart persistence, a custom `PORT`, health-check gating, the
measured shutdown duration, and the fail-fast path. Artifacts (logs, state)
land in `tests/.artifacts/` (gitignored).

Deployment audit — cheap, needs no database, safe to run before every deploy:

```bash
bash tests/audit.sh
```

It checks that the container refuses to start with `SECRET_KEY`,
`DATABASE_URL`, `JUPYTER_TOKEN` or `TRUSTED_HOSTS` missing (or `TRUSTED_HOSTS`
without `127.0.0.1`), that a Render-reserved or non-numeric `PORT` is refused,
that `$PORT` is really substituted into nginx, that the image contains no
`.env` files, agent metadata, tests/docs or stray bytecode, that every script
uses LF line endings, and that the supervisord stop budget exceeds nothing.

Optional Git guard against the two mistakes that pass locally but break this
image (CRLF in scripts, a staged `.env`):

```bash
git config core.hooksPath hooks
```

TiDB connectivity/TLS, read-only (`SELECT 1`, plus a wrong-CA negative test):

```bash
docker run -i --rm --entrypoint python --env-file .env icsc-combined:test - \
  < tests/tidb-tls-check.py
```

## What was verified, and what was not

Verified locally (Docker Desktop, 2026-12-01) — see
`tests/run-local.sh` output:

| Area | Result |
|---|---|
| Image builds from `Dockerfile.render` | ✅ |
| nginx on `$PORT`, only `10000/tcp` published; `8000`/`8888` refuse from another container | ✅ |
| JupyterLab `/` responds, `/login` present, `/lab` requires auth, invalid token rejected | ✅ |
| JupyterLab token login, API session, kernel start | ✅ |
| **JupyterLab WebSocket upgrade through nginx (HTTP 101)** | ✅ |
| CTFd `/ctf` → `/ctf/`, fresh instance → `/ctf/setup`, setup completes | ✅ |
| Every asset/link URL on the CTFd page stays under `/ctf/`; CSS and JS load | ✅ |
| CTFd session cookie path is `/ctf` | ✅ |
| Admin API through `/ctf/api` (challenge, flag, multipart upload) | ✅ |
| Player registration, listing, detail API, wrong + correct flag submission, scoring | ✅ |
| Attachment download byte-for-byte, scoreboard page + API | ✅ |
| Path traversal rejected | ✅ |
| CTFd `/healthcheck` under the prefix | ✅ |
| `/healthz` aggregation (503 when a component is down) | ✅ |
| Uploads, notebooks and scores survive a restart | ✅ |
| Graceful shutdown (`docker stop`) exits 0 with clean child shutdown | ✅ |
| Shutdown duration measured with a live kernel (< 45 s) | ✅ |
| A non-default `PORT` (12000) is used by nginx and proxying works | ✅ |
| `/healthz` returns 503 while CTFd or JupyterLab is stopped, 200 again after restart | ✅ |
| Missing/blank required env vars and a reserved `PORT` are refused at boot | ✅ |
| Image hygiene: no `.env`, `.freebuff`, tests/docs, `.git` or stray `*.pyc` | ✅ |
| Killing CTFd (while `RUNNING` and during startup/`BACKOFF`) kills the container with exit 70 and a log line | ✅ |
| Killing JupyterLab kills the container with exit 70 and a log line | ✅ |
| TiDB connection over verified TLS; wrong CA rejected | ✅ |

Not tested here (needs Render):

- Render's own build pipeline, edge TLS and WebSocket handling on
  `*.onrender.com`.
- A real Render persistent disk (mount, ownership, persistence across deploys).
- Free-plan spin-down behaviour.
- Memory/CPU under real load with 20–30 concurrent participants.

## Memory and sizing

JupyterLab + a kernel, CTFd/gunicorn and nginx in one 512 MB instance is
**tight**: idle usage is roughly 300 MB, and a notebook importing pandas/numpy
adds 150–250 MB, at which point the kernel or gunicorn can be OOM-killed.

- **Free (512 MB):** fine for a quick demo or CTFd-only usage; expect OOM risk
  once people run notebooks.
- **Starter (512 MB) + disk:** same memory, but at least persistence works.
- **Standard (2 GB), recommended:** comfortable for JupyterLab + CTFd for a
  club-sized event.

Reduce pressure by keeping `WORKERS=1` (default) and avoiding heavy imports in
kernels. If the deployment must stay free, consider running the CTF and the
notebooks on separate services — the trade-off this design avoids.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Container exits at boot: `FATAL: JUPYTER_TOKEN is not set` | Set `JUPYTER_TOKEN` (fail-closed by design). |
| `FATAL: SECRET_KEY is not set` / `DATABASE_URL is not set` | Add the missing Render env var. |
| `/ctf/` returns 400 | `TRUSTED_HOSTS` lacks the exact hostname being used; add it and redeploy. |
| `/ctf/` loads unstyled, links drop the prefix | `APPLICATION_ROOT`/`REVERSE_PROXY` overridden; use `/ctf` and `1,1,1,0,1`. |
| 502 on `/ctf/` | CTFd not up yet or crash-looping: check `[ctfd]` lines. |
| 502 on `/` | JupyterLab failed to start: check `[jupyter]` lines (root_dir permissions, token). |
| WebSocket fails in JupyterLab | A proxy is stripping `Upgrade`/`Connection`; nginx here sets both. |
| `/healthz` 503 | Response body lists which component failed (supervisord states, CTFd, JupyterLab). |
| Uploads/notebooks vanish after deploy | No disk attached (Free plan), or a different mount path than `/data`. |
| `CERTIFICATE_VERIFY_FAILED` | Wrong `ssl_ca` path or missing CA; the CA lives at `/opt/ctfd-ca/tidb-ca.pem`. |
| Container restarts in a loop | `[gateway] supervised service ... failed` in the log; fix the underlying component. |
| `FATAL: PORT=19099 is reserved by Render` | Render reserves 18012/18013/19099; unset `PORT` so Render assigns one (or pick another). |
| `FATAL: TRUSTED_HOSTS must include 127.0.0.1` | Add `127.0.0.1` to `TRUSTED_HOSTS` or `/healthz` can never pass. |
| Slow first request | Free services spin down after 15 idle minutes and take ~1 min to wake. |

## Security notes

- JupyterLab authentication is never disabled: `JUPYTER_TOKEN` is mandatory and
  the container refuses to boot without it. There is no "no auth" mode.
- CTFd's `SECRET_KEY` and TiDB credentials are environment variables, never in
  the image or the repository.
- nginx is the only public listener; the applications bind loopback.
- CTFd runs as UID 1001, JupyterLab as UID 1000; nginx workers as `www-data`.
  Only supervisord, nginx's master and the health probe run as root, inside the
  container.
- `client_max_body_size 64m` bounds upload size; the access log records the URI
  and status but never cookies, tokens or request bodies.
- TLS to TiDB is verified against the pinned CA (a wrong CA is rejected).
- Render terminates HTTPS at its edge; nginx trusts exactly one proxy layer and
  a prefix supplied by itself, not by the client.
