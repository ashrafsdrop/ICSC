# Backup and recovery runbook

## What a backup contains

Each set has a database dump, an optional uploads archive, and a manifest in
`backups/`:

| File | Contents |
|---|---|
| `ctfd-<ts>-db.sql` | Full TiDB logical dump (`CREATE DATABASE`/`USE`, schema, data, `alembic_version`) |
| `ctfd-<ts>-uploads.tar.gz` | **Local stack only:** everything under `/data/uploads` on the `ctfd-data` volume |
| `ctfd-<ts>.meta.json` | Sizes, SHA-256 hashes, source host/port/db and tool used (no password) |

On **Northflank there is no uploads volume**; challenge files live on Google
Drive. Use a database-only backup there (`-SkipUploads` / `SKIP_UPLOADS=1`).
The manifest then records `"uploads_file": null`.

Plus, during a restore, a `pre-restore-<ts>-db.sql` safety dump of the current
database.

**Not included:** `SECRET_KEY` (keep it in your secret store), the CA
(`config/tidb-ca.pem` is in the repo), Google Drive files, Vercel deployments,
Python dependencies (the image is pinned), and the disposable filesystem cache.

## How it works

- `mysqldump` runs in a pinned `mysql:8.0` container, not on the host.
- A temporary `client.cnf` (mode 0600, inside a temp directory) carries the
  credentials and TLS settings, so the password never appears in a process
  argument list. The directory is deleted on exit, even on failure.
- Dumps use:
  `--single-transaction --skip-lock-tables --set-gtid-purged=OFF
  --no-tablespaces --column-statistics=0 --hex-blob --skip-triggers
  --default-character-set=utf8mb4 --databases <db>`
- TLS is `--ssl-mode=VERIFY_IDENTITY` with the pinned CA.
- Uploads (local stack only) are archived by a one-shot `ctfd/ctfd:3.8.9`
  container attached to the `ctfd-data` volume. The stack does not need to be
  running.
- Retention: the 7 newest `ctfd-<ts>` sets are kept; older sets are deleted.
  `pre-restore-*` dumps are never auto-deleted (delete them manually once you
  are satisfied).

> **Verification status:** the backup/restore scripts were **not executed**
> in the build environment because Docker is not installed there. The TiDB
> connection, schema and TLS behaviour they depend on *were* verified directly
> against the cluster. Run the drill in [Testing](#testing-the-backup) before
> relying on them for an event.

## Taking a backup

Northflank (database only):

```powershell
cd ctfd-northflank
powershell -ExecutionPolicy Bypass -File scripts\backup.ps1 -SkipUploads
```

```bash
cd ctfd-northflank
SKIP_UPLOADS=1 bash scripts/backup.sh
```

Local stack (database + uploads):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\backup.ps1
```

```bash
bash scripts/backup.sh
```

Expected output ends with the set timestamp, sizes and manifest path. The
scripts fail loudly if:

- Docker is not running,
- `DATABASE_URL` cannot be parsed,
- `mysqldump` returns non-zero or writes an empty file,
- an uploads archive was requested but is missing/empty.

## When to back up

- Before the event (and test-restore it).
- Before any CTFd upgrade or configuration change.
- Nightly during a multi-day event.
- After the event, before shutting anything down.
- Before running `restore` (the restore script does this automatically).

For a 30-user text CTF the dump is typically a few hundred KB to a few MB. On
Northflank that is the whole backup; locally, the uploads archive is the
variable part.

## Restoring

Northflank (database only; skip local compose start/stop):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1 -Remote
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1 -Set 20261201-101500 -Remote
```

```bash
REMOTE=1 bash scripts/restore.sh
REMOTE=1 bash scripts/restore.sh 20261201-101500
```

`-Remote` / `REMOTE=1` implies database-only and does **not** run
`docker compose stop/up`, so it will not start a second CTFd against the
production TiDB. Pause the Northflank service in the UI before the drop, then
resume/redeploy it afterwards. `-SkipUploads` / `SKIP_UPLOADS=1` still controls
local compose and is intended for a local stack that has no uploads.

Local stack (database + uploads):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1
powershell -ExecutionPolicy Bypass -File scripts\restore.ps1 -Set 20261201-101500
```

```bash
bash scripts/restore.sh
bash scripts/restore.sh 20261201-101500
```

Restore does the following:

1. Reads `.env` and resolves the target database.
2. Verifies the SHA-256 hash(es) against the manifest and refuses to continue
   on a mismatch.
3. Takes a **pre-restore safety dump**; aborts if that dump fails.
4. Stops the local CTFd container (skipped in remote mode; pause the Northflank
   service in the UI instead).
5. `DROP DATABASE` / `CREATE DATABASE ctfd` (`utf8mb4`/`utf8mb4_unicode_ci`).
6. Imports the dump and reads back `alembic_version` (must be
   `48d8250d19bd` for CTFd 3.8.9).
7. Replaces `/data/uploads` from the archive **only if uploads are being
   restored**.
8. Starts CTFd locally and waits for `/healthcheck` = 200 (remote mode stops
   after the import; resume the Northflank service and check it yourself).

### Restore caveats

- **Destructive:** the current database is dropped. The safety dump is your
  rollback (`pre-restore-<ts>-db.sql`).
- **Version-sensitive:** the dump must come from CTFd 3.8.9. A newer/older
  Alembic head is reported; do not ignore it.
- **Stop writers:** the script stops the container, but do not run it while a
  second CTFd instance points at the same database.
- **Uploads are replaced wholesale** when restored. Files added after the
  backup are lost. Database-only sets and remote restores skip this step.
- **Remote mode:** the scripts still need Docker locally to run `mysqldump` and
  `mysql`. They do not control the Northflank service, so pause it first if it
  is live and verify `/healthcheck` after resuming.
- **Passwords in the URL:** the PowerShell scripts URL-decode `%XX`; the bash
  scripts assume a password without percent-encoded characters. Prefer an
  alphanumeric password for the bash path (the current one is alphanumeric).
- **Windows:** the `backups` drive must be shared with Docker Desktop.

## Disaster scenarios

### TiDB database lost or corrupted

1. Provision/confirm a TiDB database named `ctfd` (`utf8mb4`).
2. Confirm `.env` points at it and the CA is present.
3. Run `restore` with the newest verified set.
4. If the database is empty but the dump is from this stack, the import
   recreates the schema and stamps the head; no separate bootstrap is needed.

If no backup exists, there is no recovery: TiDB free tier is not a substitute
for backups.

### Uploads volume lost (local stack only)

Northflank has no uploads volume; challenge files are on Google Drive and are
not part of these backups. For the local stack:

```bash
docker volume create ctfd-data
docker run --rm -v ctfd-data:/data -v "$PWD/backups:/backup" \
  --entrypoint sh ctfd/ctfd:3.8.9 \
  -c 'tar -xzf /backup/ctfd-<ts>-uploads.tar.gz -C /data'
bash scripts/start.sh
```

### Container/host lost, TiDB intact

Northflank: redeploy the service from Git. The bootstrap step exits immediately
because the database is already stamped; uploads are not expected to survive.

Local: install Docker, copy the project and `.env`, restore uploads (above),
and start.

### Ransomware / accidental deletion on the host

Backups stored only on the same machine do not help. Copy each set to
encrypted offline storage (external drive in a locked cabinet, or an encrypted
cloud bucket) and delete it locally. Record the SHA-256 manifest separately or
verify it offline.

## Testing the backup

Run this drill before the event. It takes about 15 minutes.

1. **Backup while running.** On Northflank, create a test challenge and run
   `backup.ps1 -SkipUploads` (or `SKIP_UPLOADS=1 bash scripts/backup.sh`);
   confirm the database dump and manifest exist. On the local stack, add an
   uploaded file and confirm the uploads archive too.
2. **Corrupt test.** Copy the dump, flip one byte, run restore on the copy
   (point `backups/` at it or temporarily rename) and confirm the script
   refuses on the SHA-256 mismatch.
3. **Scratch restore.** Copy `.env` to `.env.scratch`, change the database to
   `ctfd_restore_test`, create that database, and restore with the scratch env
   (do this by temporarily swapping `.env`). Verify:
   - `alembic_version = 48d8250d19bd`;
   - the test challenge and its flag exist;
   - the uploaded file is downloadable (local stack only);
   - `/healthcheck` is green (local stack) or the Northflank service is healthy
     after resuming.
4. **Cleanup.** Drop `ctfd_restore_test` and delete the scratch env.
5. **Offsite copy.** Copy the set off the machine and verify the hash there.

A restore you have never tested is not a backup.

## Targets

| Metric | Target |
|---|---|
| RPO (max data loss) | since the last backup (nightly + before/after event) |
| RTO (time to restore) | 5–15 minutes for a small event |
| Retention | 7 sets, plus manual pre-restore dumps |
| Integrity | SHA-256 verified on every restore |

## Logs

Backup/restore output should be captured in the event log with the timestamp
and hashes. If a restore fails, keep the pre-restore dump, the failing dump,
and the full console output before retrying.
