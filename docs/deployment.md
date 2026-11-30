# Deployment guide

**Primary production path:** [northflank.md](northflank.md) — Northflank builds
`Dockerfile` from Git, runs one container, and stores data in TiDB. Read
[architecture.md](architecture.md) for the "why", and
[security.md](security.md) before exposing anything publicly.

This page covers the **optional local Docker Compose stack** (development or a
self-hosted fallback), plus upgrade and migration procedures that apply to both
paths.

## 0. Northflank in one paragraph

Push the repository contents, create a Northflank service from Git using
`Dockerfile`, expose port 8000, set the `SECRET_KEY`/`DATABASE_URL`/`TRUSTED_HOSTS`
environment variables, and let the wrapper bootstrap TiDB. No volume and no
addon are needed. Exact settings and troubleshooting are in
[northflank.md](northflank.md).

## 1. Local prerequisites

- Docker Desktop (Windows/macOS) or Docker Engine + Compose v2 (Linux).
  Verify:
  ```bash
  docker --version
  docker compose version
  docker info
  ```
- Outbound TCP 4000 to the TiDB Cloud host (TLS, not plaintext).
- The pinned CA: `config/tidb-ca.pem` (already in the repo).
- A TiDB Cloud Serverless cluster with a database named `ctfd`
  (`utf8mb4` / `utf8mb4_unicode_ci`). The cluster used by this package already
  has it, initialised and stamped at Alembic head `48d8250d19bd`.
- `.env` with real values (created by the start script from `.env.example`).

## 2. Database preparation (only if starting on a new cluster)

In the TiDB Cloud SQL console:

```sql
CREATE DATABASE IF NOT EXISTS ctfd
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;
```

Then put the connection string in `.env`:

```dotenv
DATABASE_URL=mysql+pymysql://<USER>.root:<PASSWORD>@<HOST>:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem&charset=utf8mb4
```

Rules:

- Keep the `mysql+pymysql://` scheme.
- Keep `ssl_ca`; its value is the **in-container** path
  `/opt/ctfd-ca/tidb-ca.pem`.
- Percent-encode `@ : # /` and other reserved characters in the password.
- Do not point two deployments at the same database.

### TLS CA

The repo ships `config/tidb-ca.pem` (ISRG Root X1). Verify it before trusting:

```powershell
(Get-FileHash config\tidb-ca.pem -Algorithm SHA256).Hash
# 22B557A27055B33606B6559F37703928D3E4AD79F110B407D04986E1843543D1
```

```bash
sha256sum config/tidb-ca.pem
```

Compose bind-mounts it at `/opt/ctfd-ca/tidb-ca.pem` read-only. Rotating the
CA means replacing the file and restarting; certificate hostname verification
uses the host in `DATABASE_URL`.

## 3. Start

```powershell
# Windows
cd ctfd-northflank
powershell -ExecutionPolicy Bypass -File scripts\start.ps1
```

```bash
# Linux / macOS
cd ctfd-northflank
bash scripts/start.sh
```

The start script does four things:

1. Creates `.env` from `.env.example` if missing and fills in a random
   `SECRET_KEY` (once).
2. Runs `docker compose config --quiet` to reject malformed configuration.
3. Runs the **schema bootstrap** one-shot container:
   `docker compose run --rm --no-deps --entrypoint python ctfd /opt/ctfd-bootstrap/bootstrap.py`.
   It is idempotent: if `alembic_version` already has a revision it exits
   without changing anything.
4. Starts the stack and waits up to 180 s for `/healthcheck` to return 200.

The first run pulls `ctfd/ctfd:3.8.9`. Backups additionally use the
`mysql:8.0` client image (pulled on the first backup run only).

## 4. First login

Open <http://127.0.0.1:8000/>. CTFd redirects to `/setup` until an
administrator exists. Create the admin account immediately; anyone who can
reach the port before setup completes can claim the instance.

After setup:

- Configure the CTF name, description, theme, and registration mode in
  **Admin → Config**.
- Add challenges and files.
- Do not expose port 8000 directly.

## 5. Verify

```bash
docker compose ps
docker compose logs --tail=50 ctfd
curl -fsS http://127.0.0.1:8000/healthcheck   # prints OK
```

Inside the database you can confirm the schema head:

```sql
SELECT version_num FROM alembic_version;  -- 48d8250d19bd
```

`/healthcheck` exercises both the database and CTFd config, so a green result
means the TiDB connection is genuinely working.

## 6. Stop and restart

```powershell
powershell -ExecutionPolicy Bypass -File scripts\stop.ps1
```

```bash
bash scripts/stop.sh
```

`stop` uses `docker compose down` **without `-v`**. The volume `ctfd-data` and
the TiDB database survive. Restart with the start script; the bootstrap step
is a no-op.

Never run `docker compose down -v` unless you intend to destroy uploads/logs.
It does not delete TiDB data, but it does delete the uploaded challenge files.

## 7. Public HTTPS (local stack)

Northflank terminates TLS for you; this section applies to the optional local
stack. Keep the container bound to loopback and terminate TLS in front of it.

### Caddy (simplest)

```caddy
ctf.example.org {
    reverse_proxy 127.0.0.1:8000
}
```

Caddy obtains and renews certificates automatically. Set in `.env`:

```dotenv
TRUSTED_HOSTS=ctf.example.org,localhost,127.0.0.1
```

Restart CTFd after changing `TRUSTED_HOSTS`:

```bash
docker compose up -d --force-recreate ctfd
```

### nginx

```nginx
server {
    listen 443 ssl;
    server_name ctf.example.org;
    ssl_certificate     /etc/letsencrypt/live/ctf.example.org/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/ctf.example.org/privkey.pem;

    client_max_body_size 50m;   # challenge artifacts are otherwise unlimited

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 120s;
    }
}
```

`REVERSE_PROXY=true` is already set, so CTFd trusts one forwarding layer.
If you nest proxies (CDN → nginx → CTFd), increase the trusted-proxy depth
via CTFd's config; the default trusts one layer only.

### If you cannot host a public proxy

Options that remain ৳0: a tunnel (Cloudflare Tunnel, ngrok free, localhost.run)
or serving over a club LAN. With a tunnel, set `TRUSTED_HOSTS` to the tunnel
hostname and keep the origin on loopback. Treat the tunnel vendor as part of
your trust boundary.

## 8. Upgrading CTFd

**The image tag is pinned for a reason.** A fresh CTFd on MySQL normally
replays Alembic migrations; TiDB's FK naming makes some historical migrations
unusable, and a future version may add more of the same.

Upgrade procedure:

1. Back up now and verify the backup (see backup-recovery.md).
2. Test the new tag against a **scratch database** on the same TiDB cluster:
   - copy `.env` to `.env.upgrade`, change the database name;
   - run the bootstrap script (fresh schema at the *new* model state);
   - start the app on a spare port and click through admin/challenges.
3. Only then change the tag in **both** `Dockerfile` (Northflank image) and
   `docker-compose.yml` (local stack).
4. If the entrypoint's `flask db upgrade` hits
   `Can't DROP ..._ibfk_...`, do not force it. Either:
   - apply each pending migration manually with equivalent `ALTER TABLE`
     statements (drop the actual `fk_N` name from
     `information_schema.REFERENTIAL_CONSTRAINTS`, re-add with the intended
     rule), or
   - create a fresh schema from the new models, import a data-only dump, and
     stamp the new head.
5. Keep the previous image tag recorded so you can roll back.

Do not upgrade on the morning of an event.

## 9. Moving to another machine

1. Back up (database + uploads).
2. Copy the project (without `.env`, or with it securely), especially
   `config/tidb-ca.pem`.
3. Recreate `.env` from your secret store, or copy it over a secure channel.
4. If the new machine must keep local uploads (compose only — Northflank has
   no persistent uploads), restore the volume:
   ```bash
   docker volume create ctfd-data
   docker run --rm -v ctfd-data:/data -v "$PWD/backups:/backup" \
     --entrypoint sh ctfd/ctfd:3.8.9 \
     -c 'tar -xzf /backup/ctfd-<ts>-uploads.tar.gz -C /data'
   ```
5. Run the start script. It will not re-bootstrap an already-stamped DB.

## 10. Windows notes

- Run the PowerShell scripts with an execution-policy bypass (shown above);
  they are not signed.
- Docker Desktop must be running; the scripts refuse to proceed otherwise.
- For backups, the drive holding `ctfd-northflank\backups` must be shared with
  Docker Desktop (Settings → Resources → File sharing). Without it, the
  backup container cannot write the dump.
- Use PowerShell scripts on Windows. The `.sh` scripts assume a POSIX shell
  and `docker compose`; if you run them under Git Bash, set
  `MSYS_NO_PATHCONV=1` so `/cfg`, `/backup`, `/ca.pem` are not rewritten to
  Windows paths.

## 11. Troubleshooting

| Symptom | Likely cause | Action |
|---|---|---|
| `DATABASE_URL ... placeholders` | `.env` not edited | Fill in `DATABASE_URL` |
| `Unknown database 'ctfd'` | DB not created | Create it; re-run bootstrap |
| `Can't DROP 'awards_ibfk_1'` | Migrations replayed on empty TiDB | Wipe that DB, run bootstrap instead |
| `CERTIFICATE_VERIFY_FAILED` | Wrong CA or clock skew | Check CA hash, host clock, `ssl_ca` path |
| `Access denied` | Rotated password, stale `.env` | Update `.env`, recreate container |
| 400/403 from CTFd | Host header not trusted | Update `TRUSTED_HOSTS` |
| Healthcheck times out | DB unreachable or slow | `docker compose logs ctfd`; test port 4000 |
| Port 8000 already in use | Another local service | Change the host port in compose (keep loopback) |

## 12. What "done" looks like

Local:

- `docker compose ps` shows `ctfd` as `healthy`.
- `curl http://127.0.0.1:8000/healthcheck` returns `OK`.
- `/setup` is gone and only the admin login page is reachable.
- A test challenge can be created, solved by a test user, and the score
  appears.
- A backup exists, its SHA-256 manifest validates, and a test restore into a
  scratch database succeeds.

Northflank:

- The service is healthy and its public URL serves the CTFd login page.
- Logs show `[northflank]` bootstrap followed by `Starting CTFd`.
- `GET /healthcheck` is 200 from outside.
- `/setup` is complete and admin login works.
- Drive and Vercel links open in an incognito window.
- A database-only backup (`-SkipUploads` / `SKIP_UPLOADS=1`) validates.
