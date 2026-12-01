# Verification record

**Date:** 2026-12-01
**Scope:** CTFd 3.8.9 + TiDB Cloud, packaged for Northflank (Git → Dockerfile).
**Verdict:** the **database layer is verified**; the **Northflank image and
deployment were not re-run** in this record (no Northflank account/service was
available). Docker became available during later standalone Render work.

> **Standalone Render:** its build, root-URL integration, health, SIGTERM,
> no-disk, concurrency and 512 MB memory checks are recorded in
> [render-ctfd.md](render-ctfd.md#verified-locally). This page remains the
> Northflank-specific verification record.

This page records exactly what was run, against what, and what remains.

## 1. Environment

| Item | Value |
|---|---|
| Repository | `ctfd-northflank/` |
| CTFd source used for review | `.verify/CTFd` (3.8.9) |
| Live database | TiDB Cloud Serverless, `8.0.11-TiDB-v8.5.3-serverless` |
| Database | `ctfd`, `utf8mb4` / `utf8mb4_unicode_ci` |
| TLS CA | `config/tidb-ca.pem` (ISRG Root X1) |
| Local tooling | Python 3.11 + PyMySQL/SQLAlchemy/Flask venv snapshot |
| Docker | not installed for the original Northflank pass; available later for standalone Render tests |

## 2. Verified against the live TiDB cluster

All checks used the real endpoint on port 4000 with
`?ssl_ca=config/tidb-ca.pem`. No passwords are reproduced here.

| # | Check | Result |
|---|---|---|
| 1 | Server version | `8.0.11-TiDB-v8.5.3-serverless` |
| 2 | TLS required | Plaintext connection rejected: `Connections using insecure transport are prohibited` |
| 3 | CA verification is real | A deliberately wrong CA fails with `CERTIFICATE_VERIFY_FAILED`; the pinned CA succeeds |
| 4 | CA file hash | `22B557A27055B33606B6559F37703928D3E4AD79F110B407D04986E1843543D1` |
| 5 | Full CTFd schema via `db.create_all()` | 24 CTFd tables created |
| 6 | Relations after bootstrap | 24 tables + `alembic_version` = 25 |
| 7 | Foreign keys | 39 FKs, all TiDB-generated `fk_N`, expected CASCADE/SET NULL/NO ACTION rules |
| 8 | `foreign_key_checks` | `1` (enforced) |
| 9 | Alembic head | `48d8250d19bd`, no pending revisions |
| 10 | CRUD: challenges with JSON requirements | create/read/update/delete OK |
| 11 | CRUD: flags | OK |
| 12 | CRUD: solves | OK |
| 13 | CRUD: configs | OK |
| 14 | Dedicated `ctfd` database | created and initialised |
| 15 | Bootstrap idempotency | first run created/stamped; second run reported `Database already initialised at Alembic revision 48d8250d19bd; nothing to do.` |

The bootstrap idempotency check was repeated on a disposable database
(`ctfd_boot_check`) after hardening the script for a concurrent first-boot
race; the database was dropped afterwards.

### Why the bootstrap exists (verified failure)

Replaying CTFd migrations on a fresh TiDB database fails at migration
`b295b033364d` because it executes `DROP FOREIGN KEY awards_ibfk_1`, while TiDB
names the same constraint `fk_1`. The workaround — create from models, then
stamp `48d8250d19bd` — was verified to produce a working schema and to make
`flask db upgrade` a no-op.

## 3. Repository checks

| Check | Method | Result |
|---|---|---|
| PowerShell scripts parse | `[System.Management.Automation.Language.Parser]::ParseFile` | `start.ps1`, `stop.ps1`, `health-check.ps1`, `backup.ps1`, `restore.ps1` OK |
| Bash scripts parse | `bash -n` | `start.sh`, `stop.sh`, `health-check.sh`, `backup.sh`, `restore.sh` OK |
| Northflank wrapper parses | `bash -n` | `docker/northflank-entrypoint.sh` OK |
| Python helpers compile | `python -m py_compile` | `scripts/bootstrap-tidb.py`, `docker/healthcheck.py` OK |
| Shell line endings | byte scan | LF only, no CRLF |
| `docker-compose.yml` | PyYAML `safe_load` | valid; service `ctfd` |
| `.dockerignore` | inspection | excludes `.env`, `backups/`, docs and local scripts |
| Secret scan | inspection | no real secret in `Dockerfile`, `.dockerignore`, docs, or tracked scripts; `.env` is gitignored |
| Dockerfile logic | review against CTFd 3.8.9 source | CA copied to `/opt/ctfd-ca/tidb-ca.pem`; bootstrap at `/opt/ctfd-bootstrap/bootstrap.py`; wrapper at `/usr/local/bin/ctfd-entrypoint.sh`; CMD probe at `/opt/ctfd-healthcheck/healthcheck.py`; base `USER 1001` restored |
| Entrypoint contract | review of `.verify/CTFd/Dockerfile` and `docker-entrypoint.sh` | base `ENTRYPOINT` is `/opt/CTFd/docker-entrypoint.sh`; wrapper `exec`s it after ping + bootstrap |
| Env override contract | review of `CTFd/config.py` + `config.ini` | `DATABASE_URL`, `SECRET_KEY`, `TRUSTED_HOSTS`, `REVERSE_PROXY`, `UPLOAD_FOLDER`, `LOG_FOLDER`, `SAFE_MODE` are read when `config.ini` values are empty |

## 4. Not verified (must be done on a machine with Docker / Northflank)

| # | Item | Why it matters |
|---|---|---|
| 1 | `docker build -t ctfd-tidb .` | Confirms the Dockerfile copies succeed and the wrapper is executable |
| 2 | Container start with real env | Confirms `ping.py` → bootstrap → `flask db upgrade` → gunicorn |
| 3 | `/healthcheck` from inside and outside the container | Confirms DB + config health and Host handling |
| 4 | Northflank build from Git | Confirms build context, base image pull, port/health settings |
| 5 | Northflank deploy + first-boot logs | Confirms no missing secret and correct Alembic no-op line |
| 6 | `backup.ps1` / `backup.sh` against a container | Confirms `mysqldump`, manifest, and retention |
| 7 | `restore.ps1 -Remote` / `REMOTE=1 restore.sh` | Confirms destructive restore against the production DB |
| 8 | HTTPS public access and `TRUSTED_HOSTS` | Confirms 400-free responses on the Northflank hostname |
| 9 | Google Drive links in incognito | Confirms sharing/permissions |
| 10 | Vercel challenge deployments | Confirms each web challenge is reachable |

The backup/restore scripts are additionally **unverified in this environment**
because they require Docker to run `mysql:8.0` and `ctfd/ctfd:3.8.9` one-shot
containers. Their SQL/TLS parameters match the verified direct connections,
but that is not the same as executing them.

## 5. How to finish verification

On a machine with Docker:

```bash
cd ctfd-northflank
docker build -t ctfd-tidb .
docker run --rm --env-file .env -p 127.0.0.1:8000:8000 ctfd-tidb
# watch for: waiting for TiDB -> schema head -> Starting CTFd
curl -fsS http://127.0.0.1:8000/healthcheck
```

Then deploy to Northflank per [northflank.md](northflank.md#2-northflank-service)
and confirm:

1. Build succeeds with context `.` and Dockerfile `Dockerfile`.
2. Logs contain `[northflank]` and the no-op Alembic line.
3. The public `/healthcheck` returns 200.
4. `/setup` completes and admin login works.
5. A test challenge, a test flag and a test solve work.
6. `backup.ps1 -SkipUploads` produces a manifest whose SHA-256 validates.
7. A scratch-database restore succeeds before relying on the backup.

## 6. Residual risks

- **No Northflank image build yet.** A typo in `Dockerfile` or a base-image
  change would only surface on the first Northflank build. (The separate
  standalone Render image has been built and tested.)
- **Probe Host header.** A platform HTTP probe may send the pod IP, which CTFd
  will reject unless it is listed in `TRUSTED_HOSTS`. Mitigated by using the
  CMD probe (`docker/healthcheck.py` → `127.0.0.1`). Public browser requests
  still need the exact public host in `TRUSTED_HOSTS`.
- **No persistent uploads.** Anything uploaded through CTFd is lost on
  redeploy. This is intentional; use Drive/Vercel.
- **TiDB free-tier limits.** Request Units/storage can be exhausted by abuse;
  monitor the console.
- **External dependencies.** Drive sharing can change and Vercel can hit free
  limits; test links before the event.
- **Password exposure.** The TiDB password was shared during setup and must be
  rotated before the event.
