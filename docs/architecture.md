# Architecture

## Goals

- Run CTFd 3.8.9 for a 20–30 participant club event.
- Build and host from **Git on Northflank**; one application container.
- No Redis, no self-hosted database container, no Northflank database addon.
- Persist relational data in **TiDB Cloud Serverless** (free tier).
- Keep challenge artifacts outside the platform: **Google Drive** links.
- Run web-category challenges as separate **Vercel** deployments.
- Never store secrets or challenge uploads in Git or the image.
- Be recoverable: logical database backups with integrity checks.

Non-goals: horizontal scaling, HA, more than a few hundred users, zero-RPO
disaster recovery, multi-region, persistent uploads.

## Topology

```text
                    HTTPS (Northflank-managed TLS)
 player ───────────────────────────────► Northflank service
 browser                                  ┌──────────────────────────────┐
                                          │ CTFd 3.8.9 container (UID 1001)
                                          │ gunicorn 0.0.0.0:8000        │
                                          │ 1 worker                     │
                                          └──────────────┬───────────────┘
                                                         │
                                    ┌────────────────────┼────────────────────┐
                                    │                    │                    │
                          TLS 4000 (pinned CA)      links               links
                                    │                    │                    │
                                    ▼                    ▼                    ▼
                          TiDB Cloud Serverless   Google Drive          Vercel
                          (ctfd database)         (artifacts)           (web challenges)
```

Northflank terminates TLS and forwards to container port 8000. There is **no
persistent volume**: `/opt/CTFd/uploads` and logs live in the container layer
and disappear on redeploy. That is intentional because challenge files are on
Drive and web challenges are on Vercel.

A local Docker Compose stack is included for development. It publishes
`127.0.0.1:8000` only and uses a named `ctfd-data` volume for uploads/logs.

## Components

| Component | Responsibility | Where |
|---|---|---|
| `ctfd` container | CTFd web app + Flask API | `ctfd/ctfd:3.8.9`, UID 1001 |
| `Dockerfile` | Adds CA, bootstrap script, startup wrapper to the official image | repository root |
| `docker/northflank-entrypoint.sh` | Waits for TiDB, bootstraps schema, execs stock entrypoint | inside image |
| `docker/healthcheck.py` | CMD probe against `127.0.0.1:8000/healthcheck` | inside image |
| gunicorn | HTTP server, 1 worker | inside container, `0.0.0.0:8000` |
| Northflank | Build from Git, TLS, routing, health checks, restarts | platform |
| TiDB Cloud Serverless | all relational state (users, challenges, solves, config, audit log, Alembic version) | remote, TLS 4000 |
| `config/tidb-ca.pem` | pinned root CA used to verify the TiDB endpoint | baked into image / mounted locally |
| `scripts/bootstrap-tidb.py` | idempotent schema creation + Alembic stamp | inside image / mounted locally |
| Google Drive | challenge artifact downloads | external |
| Vercel | web-category challenge applications | external |
| `backups/` | logical dumps + manifests | operator machine, gitignored |

## Request path

1. Player resolves the Northflank domain and connects over platform TLS.
2. Northflank forwards to the container on port 8000 with `Host` and
   `X-Forwarded-*` headers.
3. CTFd is configured with `REVERSE_PROXY=true`, so it trusts one proxy layer
   for scheme/host/port decisions and sets secure cookies.
4. Flask/SQLAlchemy opens a pooled PyMySQL connection to TiDB over TLS and
   verifies the server certificate against `config/tidb-ca.pem`.
5. Challenge descriptions link to Google Drive or Vercel. CTFd serves no
   uploaded artifacts in normal operation.
6. Responses return through the Northflank proxy.

## Persistence model

- **Relational state** lives only in TiDB. Losing the container is harmless.
  Losing the TiDB database is not — backups are mandatory.
- **Uploads** are ephemeral on Northflank. Do not rely on them. Use Drive links.
  The local compose stack still has a `ctfd-data` volume for testing.
- **Logs** are ephemeral on Northflank; use the platform log viewer. Local
  compose keeps them on the volume.
- **Filesystem cache** is disposable (no `REDIS_URL`), and a cache loss only
  causes slower first requests.
- **`SECRET_KEY`** lives in Northflank secrets, not the database and not the
  image.

## Database and TLS

Verified against the live cluster on 2026-12-01:

- Server reports `8.0.11-TiDB-v8.5.3-serverless`.
- Port 4000 is reachable; plaintext connections are rejected:
  `Connections using insecure transport are prohibited`.
- `?ssl_ca=<path>` enables certificate verification. A deliberately wrong CA
  fails with `CERTIFICATE_VERIFY_FAILED`, so verification is real, not
  advisory.
- Without `ssl_ca`, PyMySQL would not verify; the URL therefore always
  includes it. The CA is ISRG Root X1
  (SHA-256 `22B557A27055B33606B6559F37703928D3E4AD79F110B407D04986E1843543D1`),
  valid until 2035-06-04.
- The database is chosen explicitly (`/ctfd`), not the shared `test` schema.
  It is created with `utf8mb4` / `utf8mb4_unicode_ci`.

### Why the schema is bootstrapped instead of migrated

CTFd 3.8.9 runs `flask db upgrade` for any non-SQLite database. Replaying its
Alembic history on TiDB fails:

- Migration `b295b033364d` (2019) executes
  `DROP FOREIGN KEY awards_ibfk_1`, `files_ibfk_1`, `flags_ibfk_1`, … —
  names MySQL generates for unnamed foreign keys.
- TiDB 8.5 generates `fk_1`, `fk_2`, … instead. The real `ctfd` schema now
  contains **39 foreign keys, all named `fk_N`**, with correct
  `ON DELETE CASCADE` / `SET NULL` / `NO ACTION` rules.
- Therefore the replay aborts before creating later tables.

The supported workaround (the same strategy CTFd uses for SQLite):

1. Create every table from the current SQLAlchemy models (`db.create_all()`).
2. Write the Alembic head (`48d8250d19bd` for CTFd 3.8.9) into
   `alembic_version`.

After that, `flask db upgrade` at container start sees the head revision and
does nothing. The result was verified end-to-end: 24 CTFd tables +
`alembic_version` = 25 relations, head matches, and challenges/flags/solves/
config CRUD works.

The Northflank entrypoint runs this on every start, but it is a no-op once the
database is stamped. A race between two first-boot instances is handled by
re-checking whether the tables exist before failing.

### Foreign keys and deletes

TiDB 8.5 enforces foreign keys (`SELECT @@foreign_key_checks` → `1`). CTFd's
cascades are preserved, so deleting a challenge/user/team cleans dependent
rows as designed. Do not disable `foreign_key_checks` in normal operation.

## Scaling and limits

- `WORKERS=1` is intentional: deterministic startup, no multi-worker
  session/secret races, and enough for a small event.
- Northflank: 1 instance, recommended 0.2 vCPU / 512 MB. 256 MB is tight for
  CTFd + gunicorn.
- TiDB free tier: 25 GiB row storage and 250M Request Units/month per
  organisation. A text-only CTF for ~30 players is far below this.
- Challenge artifacts do **not** consume TiDB storage or Northflank disk; they
  live on Drive. Vercel has its own bandwidth/function limits.
- One container means no horizontal scaling. If the event grows, move to
  object storage and multiple replicas behind a load balancer (out of scope).

## Failure modes

| Failure | Impact | Mitigation |
|---|---|---|
| TiDB unreachable | `/healthcheck` fails, app unusable | Entrypoint waits; check cluster status; restore from backup if data is lost |
| Wrong/lost CA or clock skew | TLS failure on connect | CA baked into image; sync clock; rebuild if CA changes |
| Container replaced/redeployed | uploads/logs lost | Expected: artifacts on Drive; DB state in TiDB |
| `alembic_version` missing | entrypoint would replay migrations and fail | Run `bootstrap-tidb.py` (idempotent) |
| CTFd image auto-upgraded | unknown migrations may hit `_ibfk_` names | Tag is pinned; follow the upgrade procedure |
| Northflank build context wrong | `COPY` fails at build | Set context to repo root, Dockerfile `Dockerfile` |
| Proxy forwards untrusted Host | 400 responses | Set `TRUSTED_HOSTS` to the exact Northflank hostname |
| Google Drive link private/expired | players cannot download | Test every link in incognito; use "Anyone with the link" |
| Vercel project over free limits | web challenges unavailable | Keep challenges light; monitor Vercel usage |
