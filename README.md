# CTFd 3.8.9 + TiDB Cloud Serverless

A small, reproducible CTFd deployment for a club-sized event (20–30 players).
The repository now has two deployment images:

- **Northflank** — the original `Dockerfile`, `docker-compose.yml` and
  `docker/northflank-entrypoint.sh`; unchanged.
- **Standalone Render** — `Dockerfile.render-ctfd` and `render.yaml`; CTFd 3.8.9
  at `/`, one Web Service, no JupyterLab/nginx/supervisor/Redis/PostgreSQL and
  no persistent disk.

Both use the same **TiDB Cloud Serverless** database, the same idempotent
schema bootstrap and the same pinned CA. All durable state is in TiDB; uploads
and logs are ephemeral by design.

- **CTFd 3.8.9** — official `ctfd/ctfd:3.8.9` image, non-root UID 1001.
- **Google Drive** — challenge artifacts are linked, never uploaded to CTFd.
- **Vercel** — web-category challenges run as separate deployments and are
  linked from CTFd.

## Standalone CTFd on Render (active)

The active Render deployment serves **CTFd at `/`** from one Docker Web Service:

```text
https://<service>.onrender.com/       -> CTFd 3.8.9
https://<service>.onrender.com/healthz -> 200 ready / 503 unavailable
```

- Build file: `Dockerfile.render-ctfd`; Blueprint: `render.yaml`.
- Database: existing TiDB Cloud Serverless, MySQL protocol over verified TLS.
- No persistent disk: uploads/logs live under `/tmp/ctfd/` and are lost on
  restart/redeploy/spin-down. TiDB holds users, challenges, flags and scores.
- Gunicorn binds `0.0.0.0:$PORT` (Render-injected; never hardcoded).
- `/healthz` uses CTFd's cached health checks and returns 503 when unavailable.
- Render dashboard settings, environment variables, TLS details, memory notes
  and limitations: **[docs/render-ctfd.md](docs/render-ctfd.md)**.

```bash
docker build -f Dockerfile.render-ctfd -t icsc-ctfd .
bash tests/audit-ctfd.sh           # fast audit (no database needed)
bash tests/run-local-ctfd.sh       # root URL + API + SIGTERM + memory test
```

## Legacy alternative: JupyterLab + CTFd on one Render Web Service

The older combined image serves **JupyterLab on `/` and CTFd on `/ctf/`** from a
single Render Web Service, with nginx as the only public listener:

```text
https://<service>.onrender.com/      -> JupyterLab  (127.0.0.1:8888)
https://<service>.onrender.com/ctf/  -> CTFd        (127.0.0.1:8000)
https://<service>.onrender.com/healthz -> aggregated health
```

- Build file: `Dockerfile.render` (the Northflank `Dockerfile` is unchanged).
- Database: the same TiDB Cloud database, same bootstrap and pinned CA.
- Persistence: one Render disk at `/data` (uploads, logs, notebooks, Jupyter
  settings).
- Process management: supervisord, graceful shutdown, fail-fast on a dead
  service (exit 70), `/healthz` that is 200 only when everything works.
- It is retained for reference; `render.yaml` now targets the standalone CTFd
  image. See **[docs/render-combined.md](docs/render-combined.md)**.

```bash
docker build -f Dockerfile.render -t icsc-combined .
bash tests/audit.sh           # combined-image audit (no database needed)
bash tests/run-local.sh       # combined local integration suite
```

> **Security notice:** the TiDB password was shared in plain text during setup.
> **Rotate it now** in the TiDB Cloud console, then update the Northflank
> secret, the Render `DATABASE_URL` secret and `.env`. See
> [docs/security.md](docs/security.md).

## Architecture

```text
players ──HTTPS──► Render (standalone CTFd)  or  Northflank (CTFd)
                        │                              │
                        └──────────┬───────────────────┘
                                   ├── TLS 4000 ──► TiDB Cloud Serverless (ctfd DB)
                                   ├── link ──────► Google Drive (files)
                                   └── link ──────► Vercel (web challenges)
```

Only CTFd is public. TiDB is reachable only over verified TLS. Challenge files
and web challenges are outside the CTFd host, so there is no volume to manage.

## Status: what was verified, and what was not

The original Northflank database layer and repository files were tested against
the **real TiDB cluster** from this package. The standalone Render image was
subsequently built and exercised locally with a throwaway MySQL database; its
root URL, setup/login/registration, API, health, SIGTERM and 512 MB memory
behaviour are covered by `tests/run-local-ctfd.sh`. Production TiDB is only
touched by the read-only TLS check. No Render or Northflank service is created
or deployed by this repository's tests.

| Area | Status |
|---|---|
| TiDB reachable on port 4000, TLS required | ✅ verified |
| CA pinning (`config/tidb-ca.pem`) rejects a wrong CA | ✅ verified |
| Full CTFd 3.8.9 schema on TiDB (`db.create_all`, 24 tables) | ✅ verified |
| Alembic head stamped (`48d8250d19bd`), no pending migrations | ✅ verified |
| CRUD: challenges/JSON requirements/flags/solves/config | ✅ verified |
| Dedicated `ctfd` database created and initialised | ✅ verified |
| Bootstrap script idempotency (create + re-run no-op) | ✅ verified |
| Dockerfile / entrypoint wrapper syntax and logic review | ✅ reviewed |
| `docker build` of the standalone Render image | ✅ run locally |
| Standalone Render root URL, API, health, SIGTERM, 512 MB test | ✅ run locally |
| `docker build` of the Northflank image | ⚠️ not re-run here; Northflank files unchanged |
| Northflank service creation and live deploy | ⚠️ not run (no account access) |
| `backup`/`restore` against a live container | ⚠️ not re-run here |

Full evidence: [docs/verification.md](docs/verification.md).

## Deploy to Northflank (original path)

1. Push the **contents of `ctfd-northflank/`** as a Git repository root. The
   `Dockerfile`, `config/tidb-ca.pem`, `scripts/bootstrap-tidb.py`, and both
   `docker/*.sh`/`docker/*.py` helpers must keep those paths.
2. In Northflank: **Create service → Deploy from Git**, select the repo/branch,
   build type **Dockerfile**, context `.`, Dockerfile `Dockerfile`.
3. Port **8000**, CMD health check `python /opt/ctfd-healthcheck/healthcheck.py`,
   no volume, no addon.
4. Add the secrets `SECRET_KEY` and `DATABASE_URL`, plus `TRUSTED_HOSTS`,
   `WORKERS=1`, `REVERSE_PROXY=true`, `SAFE_MODE=true`.
5. Deploy and watch for the `[northflank]` startup lines.
6. Open the public URL, finish `/setup`, then re-check `/healthcheck`.

Full step-by-step, env values, costs and troubleshooting:
**[docs/northflank.md](docs/northflank.md)**.

### Required environment (summary)

| Variable | Value |
|---|---|
| `SECRET_KEY` | long random value, stored as a Northflank secret |
| `DATABASE_URL` | `mysql+pymysql://<USER>.root:<PASSWORD>@<HOST>:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem&charset=utf8mb4` |
| `TRUSTED_HOSTS` | `<your-service>.code.run,localhost,127.0.0.1` |
| `WORKERS` | `1` |
| `REVERSE_PROXY` | `true` |
| `SAFE_MODE` | `true` unless you load plugins |

The CA is baked into the image at `/opt/ctfd-ca/tidb-ca.pem`; do not remove
`ssl_ca` from `DATABASE_URL`.

## Local development (optional)

Docker Compose is kept for testing the same image and config locally:

```powershell
cd ctfd-northflank
powershell -ExecutionPolicy Bypass -File scripts/start.ps1
```

```bash
cd ctfd-northflank
bash scripts/start.sh
```

Open <http://127.0.0.1:8000/>, complete `/setup`, and use the health/stop
scripts from `scripts/`. The local stack publishes loopback only.

Local notes:
- `docker-compose.yml` mounts the CA and bootstrap script read-only and uses a
  named `ctfd-data` volume for uploads/logs.
- The Northflank image uses `Dockerfile` instead and does not need the volume.
- `TRUSTED_HOSTS=localhost,127.0.0.1` is sufficient locally.

## ICSC-theme

The repository includes an ICSC CTFd theme inspired by
<https://ctf.hiddeninvestigations.net/>:

- `themes/ICSC-theme/static/css/hidden.css`
- `themes/ICSC-theme/templates/base.html`
- `themes/ICSC-theme/templates/` (full CTFd core theme copy)

The Docker build includes the theme and replaces only the core `base.html` and
`page.html` templates. On `/`, the landing page is customized; other static
pages continue to render their configured content.

For a safe design preview, use a throwaway SQLite database (not the TiDB
credentials in `.env`). This also works if port `8000` is already in use:

```powershell
docker run --rm -d --name ctfd-theme-preview `
  -e SECRET_KEY=local-theme-preview-only `
  -e DATABASE_URL=sqlite:////tmp/ctfd-preview.db `
  -e UPLOAD_FOLDER=/tmp/ctfd/uploads `
  -e LOG_FOLDER=/tmp/ctfd/logs `
  -e TRUSTED_HOSTS=localhost,127.0.0.1 `
  -e SAFE_MODE=true `
  -p 127.0.0.1:8001:8000 `
  -v "${PWD}/themes/ICSC-theme:/opt/CTFd/CTFd/themes/ICSC-theme:ro" `
  -v "${PWD}/themes/ICSC-theme/templates/base.html:/opt/CTFd/CTFd/themes/core/templates/base.html:ro" `
  -v "${PWD}/themes/ICSC-theme/templates/page.html:/opt/CTFd/CTFd/themes/core/templates/page.html:ro" `
  ctfd/ctfd:3.8.9
```

Open <http://127.0.0.1:8001/> and visit `/setup` if CTFd asks you to initialize
the local instance. Stop the preview with
`docker stop ctfd-theme-preview`. The standalone and Northflank Docker builds
copy the theme into CTFd so it is available after deployment.

## Why TiDB needs a bootstrap step

CTFd normally replays every Alembic migration on a fresh MySQL database.
Migration `b295b033364d` hard-codes MySQL's generated FK names
(`awards_ibfk_1`, …), while TiDB names unnamed foreign keys `fk_1`, `fk_2`, …
so the replay aborts.

This repository therefore creates the schema from CTFd's models once and stamps
Alembic head `48d8250d19bd` (the same strategy CTFd uses for SQLite). Afterwards
`flask db upgrade` at startup is a no-op. The idempotent helper is
`scripts/bootstrap-tidb.py`; both the local start script and the Northflank
entrypoint run it automatically. The `ctfd` database is already initialised.

## Challenge delivery

### Artifacts on Google Drive

Upload the file to Drive, share it as **Anyone with the link**, and put the link
in the challenge description. Do not upload artifacts through CTFd.

- View: `https://drive.google.com/file/d/<FILE_ID>/view`
- Download: `https://drive.google.com/uc?export=download&id=<FILE_ID>`

Warn players about Drive's large-file virus-scan page. Drive links are **not**
gated by CTFd: any player can reshare them, so never put flags/solutions there.

### Web challenges on Vercel

Deploy each web challenge as its own Vercel project and link it from CTFd.
Keep challenge source repositories private or keep flags in Vercel environment
variables, not in client bundles. Use separate projects so one challenge can be
redeployed or taken down independently.

Details and caveats: [docs/northflank.md](docs/northflank.md#6-challenge-delivery-without-uploads).

## Backup and restore

Northflank has no uploads volume, so use **database-only** backups there.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\backup.ps1 -SkipUploads
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1 -Remote
```

```bash
SKIP_UPLOADS=1 bash scripts/backup.sh
REMOTE=1 bash scripts/restore.sh
```

Each set contains a logical TiDB dump and a JSON manifest with SHA-256 hashes
(7 sets retained). Restore verifies the hash, takes a pre-restore safety dump,
and stops CTFd while the database is replaced. Local deployments can still back
up the `ctfd-data` volume by omitting the skip flag.

Full runbook: [docs/backup-recovery.md](docs/backup-recovery.md).

## Files

```text
ctfd-northflank/
├─ Dockerfile                     Northflank image (CA + bootstrap + wrapper)
├─ Dockerfile.render-ctfd         standalone Render CTFd image (active)
├─ Dockerfile.render              legacy combined JupyterLab + CTFd image
├─ render.yaml                    Render Blueprint for standalone CTFd
├─ .dockerignore                  keeps .env, backups and docs out of images
├─ docker/northflank-entrypoint.sh wait for TiDB → bootstrap → CTFd entrypoint
├─ docker/healthcheck.py          Northflank CMD probe
├─ docker/render-ctfd/            Render entrypoint, /healthz wrapper, probe
├─ docker/render/                 legacy combined entrypoint, nginx, supervisor,
│                                 health aggregator, fail-fast listener
├─ tests/                         local integration + persistence + TiDB TLS
├─ tests/run-local-ctfd.sh        standalone Render integration + memory test
├─ tests/audit-ctfd.sh            standalone Render deployment audit
├─ docker-compose.yml             optional local Northflank-style stack
├─ .env.example                   template (placeholders only)
├─ .env                           REAL secrets — gitignored, never commit
├─ config/tidb-ca.pem             pinned ISRG Root X1 CA
├─ scripts/
│  ├─ bootstrap-tidb.py           create schema + stamp Alembic head (idempotent)
│  ├─ start.ps1 / start.sh        local: validate → bootstrap → up → health
│  ├─ stop.ps1 / stop.sh          local: compose down (data preserved)
│  ├─ health-check.*              /healthcheck probe
│  ├─ backup.ps1 / backup.sh      TiDB dump (+ optional uploads) + manifest
│  └─ restore.ps1 / restore.sh    verify → safety dump → restore → health
└─ docs/
   ├─ render-ctfd.md              standalone CTFd on Render (active)
   ├─ northflank.md               Git → Northflank deployment
   ├─ architecture.md             components, data flow, TiDB compatibility
   ├─ deployment.md               local deployment, reverse proxy, upgrades
   ├─ backup-recovery.md          backup/restore/DR runbook
   ├─ security.md                 threat model, hardening, incident response
   ├─ render-combined.md          legacy JupyterLab + CTFd Render service
   ├─ verification.md             exactly what was tested (and what was not)
   └─ 00-decision-report.md       decision trail + Northflank revision
```

## Cost

- **Northflank:** card required. Listed compute ≈ **$5.40/mo** for the
  recommended 0.2 vCPU / 512 MB, or ≈ **$2.70/mo** for 0.1 vCPU / 256 MB
  (tight). A free allowance may offset some or all of this; check billing. No
  volume.
- **TiDB Cloud Serverless:** free tier, $0.
- **Vercel / Google Drive:** free tiers, $0 within limits.

Verify current pricing before deploying; see
[docs/northflank.md](docs/northflank.md#8-cost).

## Upgrading CTFd — read this first

The image tag is pinned deliberately. A future CTFd may add migrations that
hard-code `*_ibfk_*` names and fail on TiDB.

1. Back up and test-restore into a scratch database.
2. Test the new tag against a scratch database with the bootstrap script.
3. Change the tag in `Dockerfile` **and** `docker-compose.yml`.
4. Deploy; watch the entrypoint logs.
5. If a migration fails on a foreign-key name, stop. Fix it with equivalent
   `ALTER TABLE` statements or rebuild the schema and import data, then stamp
   the new head.

Do not bump the tag blindly on an event day. Details:
[docs/deployment.md](docs/deployment.md#8-upgrading-ctfd).

## Troubleshooting

| Symptom | Check |
|---|---|
| Northflank build fails at `COPY config/tidb-ca.pem` | Build context must be the repo root; Dockerfile path `Dockerfile` |
| Container restarts, `Unknown database 'ctfd'` | Create the `ctfd` database (`utf8mb4`) in TiDB |
| `/healthcheck` not green | Northflank logs; TiDB status; TLS CA path; host clock |
| 400 on the public URL | `TRUSTED_HOSTS` missing the exact host; redeploy |
| `CERTIFICATE_VERIFY_FAILED` | Wrong `ssl_ca` path, missing CA in image, or clock skew |
| `Can't DROP 'awards_ibfk_1'` | Bootstrap was skipped on a fresh DB; let it run |
| Uploads vanish after redeploy | Expected: no volume. Artifacts belong on Drive/Vercel |
| Backup exit 2 | Docker not running, or `.env` has an unparsable `DATABASE_URL` |

## License / provenance

CTFd is Apache-2.0 (© CTFd LLC). The CA certificate is the public ISRG Root X1
from Let's Encrypt. This repository is deployment glue, not a CTFd fork.
# ICSC
