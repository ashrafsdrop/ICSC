# Deploying CTFd to Northflank (from Git)

Target architecture:

```text
players ──HTTPS──► Northflank (CTFd 3.8.9 container, this repo)
                         │
                         ├── TLS 4000 → TiDB Cloud Serverless (database)
                         └── links → Google Drive (challenge artifacts)
                                      Vercel (web challenges)
```

- Northflank builds this repository with `Dockerfile` and serves CTFd on
  port 8000 over the platform's HTTPS domain.
- TiDB stays as the database; it is **not** an addon inside Northflank.
- No persistent volume is required: challenge artifacts are on Google Drive,
  web challenges are separate Vercel deployments, and CTFd uploads are ephemeral
  and not used for event files.
- A payment method is required by Northflank (confirmed). See [cost](#cost).

## 1. Repository layout

Push the **contents of `ctfd-northflank/`** as the repository root. The
Dockerfile, CA, and bootstrap script must be at these paths:

```text
Dockerfile
.dockerignore
config/tidb-ca.pem
scripts/bootstrap-tidb.py
docker/northflank-entrypoint.sh
docker/healthcheck.py
```

If this folder is not yet a Git repository:

```bash
cd ctfd-northflank
git init
git add .
git commit -m "CTFd 3.8.9 + TiDB for Northflank"
git branch -M main
git remote add origin https://github.com/<you>/<repo>.git
git push -u origin main
```

In this workspace the repository is **already initialised** on `main` with
commits; you only need to add a remote and push.

Before pushing:

```bash
git status --short          # .env, backups/, *.sql must NOT be listed
```

`.env` contains the real TiDB password and is gitignored. Configure secrets in
Northflank, not in Git.

## 2. Northflank service

1. Create a project (e.g. `iubat-ctf`).
2. **Create service → Deploy from Git** (or "Build from repository").
3. Connect GitHub/GitLab and select the repository and `main` branch.
4. Build settings:
   - **Build type:** Dockerfile
   - **Build context:** `.` (repository root)
   - **Dockerfile path:** `Dockerfile`
5. Resources:
   - Recommended: **0.2 vCPU / 512 MB** (`nf-compute-20`). 256 MB is tight for
     CTFd + gunicorn.
   - Instances: 1.
   - No persistent volume.
   - No Northflank database addon, no Redis.
6. Networking:
   - **Internal/Public port:** `8000` (HTTP).
   - Generate a public domain, or attach a custom domain later.
7. Health check:
   - **Type: CMD (recommended)**
   - **Command:** `python /opt/ctfd-healthcheck/healthcheck.py`
   - Initial delay/grace: `180s`
   - Interval: `30s`, timeout: `5s`, failures: `3`
   - The script requests `http://127.0.0.1:8000/healthcheck`, so the Host header
     is `127.0.0.1:8000` and is trusted by the documented `TRUSTED_HOSTS`.
   - Do **not** rely on an HTTP probe unless you know which Host header it
     sends. CTFd validates the Host on every request, and a Kubernetes-style
     HTTP probe can send the pod IP, which cannot be pre-listed.
8. Environment variables/secrets (see next section), then deploy.

Northflank pulls the base image `ctfd/ctfd:3.8.9`, copies in the CA/bootstrap/
wrapper/health probe, and starts the wrapper.

## 3. Environment variables

| Key | Secret? | Value |
|---|---|---|
| `SECRET_KEY` | **yes** | Long random value. Generate once and keep it. |
| `DATABASE_URL` | **yes** | `mysql+pymysql://<USER>.root:<PASSWORD>@<HOST>:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem&charset=utf8mb4` |
| `WORKERS` | no | `1` (already the image default) |
| `REVERSE_PROXY` | no | `true` (already the image default) |
| `TRUSTED_HOSTS` | no | `<your-public-host>,localhost,127.0.0.1` |
| `SAFE_MODE` | no | `true` unless you intentionally load plugins |
| `SKIP_BOOTSTRAP` | no | `false` (default). Only set `true` in an emergency. |

Generate `SECRET_KEY` locally:

```powershell
$b = New-Object byte[] 64
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
[Convert]::ToBase64String($b)
```

```bash
openssl rand -base64 64 | tr -d '\n'
```

Notes:

- Keep `ssl_ca` exactly as `/opt/ctfd-ca/tidb-ca.pem`; the CA is baked into
  the image at that path.
- Percent-encode reserved characters in the password (`@` → `%40`, `:` →
  `%3A`, `#` → `%23`, `/` → `%2F`).
- Do not paste the password into build args, Dockerfile, or the repository.
- If your password was exposed while setting this up, rotate it first
  ([security.md](security.md)).

## 4. First boot

The container entrypoint does:

1. `python ping.py` — waits for TiDB to accept connections (does not
   crash-loop while the DB is briefly unavailable).
2. `python /opt/ctfd-bootstrap/bootstrap.py` — creates the 24 CTFd tables from
   the models and stamps Alembic head `48d8250d19bd` **only if the database is
   not stamped yet**. On later restarts it is a no-op.
3. The stock CTFd entrypoint — `flask db upgrade` (no-op), then gunicorn on
   `0.0.0.0:8000`.

Expect these log lines:

```text
[northflank] waiting for TiDB to accept connections
... is ready
[northflank] ensuring the CTFd schema is at the expected Alembic head
Database already initialised at Alembic revision 48d8250d19bd; nothing to do.
[northflank] handing over to the stock CTFd entrypoint
Starting CTFd
```

If the database is fresh, the bootstrap line reports `Created 24 tables and
stamped Alembic head 48d8250d19bd.`

## 5. Finish setup

1. Open the Northflank public URL.
2. If you see `400 Bad Request`, the Host header is not trusted:
   - copy the exact hostname from the URL (e.g. `ctfd-iubat-ctf.code.run`);
   - set `TRUSTED_HOSTS=<that-host>,localhost,127.0.0.1`;
   - redeploy.
   The CMD health check is unaffected because it uses `127.0.0.1`, but public
   browser requests still need the exact public host in `TRUSTED_HOSTS`.
   `.code.run` alone is not enough: a leading dot matches subdomains, not the
   bare domain, so include the exact host too.
3. Go to `/setup` and create the administrator account immediately. Until
   that is done, anyone with the URL can claim the instance.
4. Configure the CTF name, description, registration mode, and scoreboard.
5. Verify:
   - `GET /healthcheck` returns `OK`;
   - a test challenge can be solved;
   - the admin audit log works.

## 6. Challenge delivery without uploads

### Artifacts on Google Drive

Do not upload challenge files through CTFd. Instead:

1. Upload the artifact to Google Drive.
2. Share → **Anyone with the link** (Viewer).
3. Copy a usable link:
   - View page: `https://drive.google.com/file/d/<FILE_ID>/view`
   - Direct download: `https://drive.google.com/uc?export=download&id=<FILE_ID>`
4. Paste the link into the challenge description:

   ```html
   Download: <a href="https://drive.google.com/file/d/FILE_ID/view" target="_blank" rel="noopener">challenge.zip</a>
   ```

Caveats:

- Drive links are **not access-controlled by CTFd**. Any player can share the
  link; do not use this for flags or solutions.
- Large files trigger Drive's virus-scan warning; document the
  "Download anyway" step.
- Drive quotas/rate limits can throttle a burst of downloads. For large
  events, host static files on Vercel/Cloudflare R2 instead.
- Drive is an external dependency: test every link from an incognito window
  before the event.

### Web challenges on Vercel

Deploy each web challenge as its own Vercel project and link it from CTFd:

```text
Challenge: Web 101
URL: https://web-101.vercel.app
Flag: CTFd challenge "Web 101" (static flag or regex)
```

Guidance:

- Keep the challenge source repository **private**; if the flag is in the
  source and the repo is public, the challenge is already solved.
- Put secrets/flags in Vercel environment variables, not in client bundles.
- Free Vercel limits (bandwidth/function invocations) are shared per account;
  keep challenges lightweight during the event.
- Use separate Vercel projects so one challenge can be redeployed or taken
  down independently.
- If a challenge needs a persistent database, it needs its own free service;
  the CTFd TiDB database is not exposed to players.

## 7. Updating

Push to the connected branch; Northflank rebuilds and rolls out.

- Database data persists in TiDB across redeploys.
- Uploaded files and logs are **ephemeral** (no volume); do not rely on them.
- The bootstrap step is a no-op after the first successful stamp.
- To roll back, redeploy the previous Git commit or the previous image build
  in Northflank.
- Before adopting a new CTFd version, read the upgrade warning in
  [deployment.md](deployment.md#8-upgrading-ctfd).

### Backups on Northflank

There is no uploads volume, so back up the database only. The scripts need
Docker locally (they run `mysqldump` in a `mysql:8.0` container):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\backup.ps1 -SkipUploads
# pause the Northflank service before restoring
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1 -Remote
```

```bash
SKIP_UPLOADS=1 bash scripts/backup.sh
# pause the Northflank service before restoring
REMOTE=1 bash scripts/restore.sh
```

`-Remote` / `REMOTE=1` skips local `docker compose` start/stop, so it cannot
start a second CTFd against the production database. Resume/redeploy the
service and verify `/healthcheck` afterwards. Full runbook:
[backup-recovery.md](backup-recovery.md).

## 8. Cost

Northflank requires a card. Listed compute prices (before any free allowance;
verify current billing):

| Item | Approx. cost |
|---|---|
| Northflank compute 0.2 vCPU / 512 MB | ~$5.40/month |
| Northflank compute 0.1 vCPU / 256 MB (tight) | ~$2.70/month |
| Persistent volume | **not used** |
| TiDB Cloud Serverless | $0 (free tier) |
| Vercel (web challenges) | $0 (free tier, within limits) |
| Google Drive (artifacts) | $0 (within 15 GB) |

Northflank's free allowance may offset some or all of the compute charge.
Check the billing page after the first deploy; values here are from the
2026-12-01 pricing page.

## 9. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Build fails at `COPY config/tidb-ca.pem` | Build context is not the repository root; set context `.` and Dockerfile path `Dockerfile` |
| Container restarts, logs show `Unknown database 'ctfd'` | Create the `ctfd` database (`utf8mb4`) in TiDB |
| `CERTIFICATE_VERIFY_FAILED` | CA missing from image, wrong `ssl_ca` path, or host clock |
| `Access denied` | Rotated password not updated in the Northflank secret |
| 400 on the public URL | `TRUSTED_HOSTS` missing the exact host; update and redeploy |
| Health check fails but the URL works | Run the CMD probe `python /opt/ctfd-healthcheck/healthcheck.py`; ensure `TRUSTED_HOSTS` includes `127.0.0.1`; inspect container logs and TiDB status |
| `Can't DROP 'awards_ibfk_1'` | `SKIP_BOOTSTRAP=true` was set on a fresh DB, or a migration was forced; let the bootstrap run |
| Uploaded files vanish after redeploy | Expected: no volume. Use Drive/Vercel |
| TiDB connection refused | Cluster paused/over quota, or IP allowlist enabled without Northflank egress |

## 10. Pre-event checklist

- [ ] Exposed TiDB password rotated; secret updated in Northflank.
- [ ] `SECRET_KEY` stored in Northflank and a password manager.
- [ ] `TRUSTED_HOSTS` matches the public hostname.
- [ ] `/healthcheck` green in Northflank and from outside.
- [ ] `/setup` completed; admin password strong.
- [ ] Every Drive link opens in incognito.
- [ ] Every Vercel challenge is reachable; flags are not in public repos.
- [ ] Backup of TiDB taken and test-restored.
- [ ] Cost/limits reviewed (Northflank compute, Vercel bandwidth, Drive quota).
