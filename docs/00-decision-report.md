# CTFd on Northflank — Decision Report

> **Revision 3 — 2026-12-01 (current; supersedes Revision 2 below).**
> The organiser added a payment method, so the zero-cost constraint is
> relaxed. **Northflank is now the chosen target.**
>
> Current architecture: **CTFd 3.8.9 built from Git on Northflank** +
> **TiDB Cloud Serverless** (dedicated `ctfd` database, no Northflank addon, no
> Redis, no persistent volume). Challenge artifacts are **Google Drive links**;
> web-category challenges are separate **Vercel** deployments.
>
> Cost: **list price ≈$5.40/month** for the recommended 0.2 vCPU / 512 MB, or
> ≈$2.70/month for 0.1 vCPU / 256 MB (tight). Northflank's free allowance may
> offset some or all of this; verify your billing. No volume charge.
>
> The sections between this notice and the final "Revision 3" section are the
> historical zero-cost analysis and are retained as evidence. Where they say
> "do not deploy to Northflank", "SQLite", `/data`, or "৳0", they are
> **superseded** by this revision and by [northflank.md](northflank.md).

**Date:** 2026-12-01 · **Author:** CTFd/DevOps · **Status:** Superseded by Revision 3 — Northflank accepted with a payment method

## TL;DR

Northflank's free Sandbox plan **does not satisfy the project's
non-negotiable constraints** with 2026-12-01 pricing:

1. ❌ A **payment method (card) is required** to create *any* resources.
   → violates "no credit/debit card"
2. ❌ **Persistent disk is charged at $0.11657/GiB/month** and is **not
   included** in the free allowance.
   → violates "strictly ৳0/month"
3. ⚠️ Smallest usable compute is $2.70/month (0.1 vCPU / 256 MB);
   CTFd needs ≥512 MB under 20-30 concurrent participants.

**Per the project spec** ("If Northflank requires a payment card or paid
persistent storage, STOP and report the issue"): we stop, and the decision
is recorded here. We do **not** silently introduce paid resources.
We also do **not** claim a successful Northflank deployment.

The `ctfd-northflank/` folder contains a **local Docker Compose stack**
that runs **identically to what you would ship to any container-PaaS**
(Northflank, Render, Koyeb, Cloud, VPS), so the same configuration is
reusable if a budget later allows a card, or if you self-host. This
document keeps the Northflank research **as evidence** for that decision.

## Verified facts

All items verified from Northflank's own pages on **2026-12-01** (with
direct links). Third-party trackers that say "no card required" on
Northflank **contradict** Northflank's primary documentation and are not
relied on in this report.

| # | Question | Finding | Source |
|---|----------|---------|--------|
| 1 | New user can register without a card? | **No.** "all users must add a payment method to start creating resources on Northflank, regardless of plan selection." | [Pricing docs](https://northflank.com/docs/v1/application/billing/pricing-on-northflank) + [pricing page](https://northflank.com/pricing) ("A valid payment method is required to help prevent abuse.") |
| 2 | Free Sandbox available without payment verification? | **No.** Same statement, plus [Add a card](https://northflank.com/docs/v1/application/billing/add-a-card). | same |
| 3 | Always-running application service in the free allowance? | **Yes**, within the $20/month allowance + 2 services / 2 jobs / 1 addon | [pricing](https://northflank.com/pricing) |
| 4 | CPU / RAM | Smallest `nf-compute-10`: **0.1 vCPU / 256 MB**. Next: `nf-compute-20` (0.2 vCPU / 512 MB). Next: `nf-compute-50` (0.5 vCPU / 1 GB). **All three paid**, the 256 MB one is $2.70/mo. | [pricing](https://northflank.com/pricing) + [quotas](https://northflank.com/docs/v1/application/billing/resource-plans-and-quotas) |
| 5 | Persistent volumes in free allowance? | **No.** "Persistent disk: **$0.11657/GiB/month**". Free allowance is $20/month of **resources** (compute), not storage. | [pricing table](https://northflank.com/pricing) |
| 6 | Persistent volume pricing / limits | $0.11657/GiB/mo (NVMe); first 3,000 IOPS + 140 MiB/s per disk included; additional IOPS $7.37/1,000, additional throughput $5.85/100 MiB/s; volume can't shrink. | [pricing table](https://northflank.com/pricing) + [add-a-volume](https://northflank.com/docs/v1/application/databases-and-persistence/add-a-volume) |
| 7 | Public HTTPS URL for free? | **Only if a card is on file**, since creating a service requires a card. | [pricing](https://northflank.com/pricing) |
| 8 | Free services sleep / restart / execution limits? | No sleeping on the free plan ("Always on, no sleeping") — but the **mandatory card** + paid volume/compute make it non-zero-cost. | [pricing](https://northflank.com/pricing) |

### Cost model for a realistic 20-30 participant stack on Northflank

| Component | Plan | Monthly |
|---|---|---|
| CTFd service, 0.2 vCPU / 512 MB (`nf-compute-20`) | min. workable (256 MB is tight) | **$5.40** |
| CTFd service, 0.5 vCPU / 1 GB (`nf-compute-50`) | comfortable | **$12.00** |
| Persistent volume (10 GiB for uploads+db+logs) | required for persistence | **$1.17** |
| Egress (5 GB/mo over 20-30 users downloading challenges) | | **$0.30** |
| **Total** | | **$6.87 – $13.47 / month** |

A card is required on file; the "free" $20 allowance would not cover the
volume, and is not "free" because it requires a card. **This does not meet
the ৳0 constraint.**

## What CTFd itself requires (from the 3.8.9 source)

The `Dockerfile`, `docker-entrypoint.sh`, `CTFd/config.py`,
`CTFd/utils/health.py`, and `CTFd/views.py` from
[CTFd/CTFd@3.8.9](https://github.com/CTFd/CTFd/tree/3.8.9) were read
directly (see `.verify/CTFd` — a shallow clone kept next to this folder
for reference; delete it if you want the repo to stay minimal).
Verified, relevant facts:

- Runs as **UID 1001 (non-root)** via `Dockerfile` (`USER 1001`, `ctfd`).
- **Listens on `0.0.0.0:8000`** (`gunicorn ... --bind '0.0.0.0:8000'` in `docker-entrypoint.sh`).
- **Default SQLite location**: `sqlite:///{package_dir}/ctfd.db` → in the
  image that is `/opt/CTFd/ctfd.db`. We **override** it to
  `sqlite:////data/ctfd.db` by setting the standard `DATABASE_URL`
  (a variable CTFd actually reads — see `CTFd/config.py` `DATABASE_URL`
  handling).
- **Default uploads**: `{package_dir}/uploads` (we override with `UPLOAD_FOLDER=/data/uploads`).
- **Default logs**: `{package_dir}/logs` (we override with `LOG_FOLDER=/data/logs`).
- **Cache**: when `REDIS_URL` is unset → `CACHE_TYPE="filesystem"` and it
  writes to `.data/filesystem_cache` relative to the package dir **by
  default**. This is exactly what the project spec requires (no Redis).
  We never set `REDIS_URL`, so filesystem cache is the guaranteed mode.
- **Health endpoint**: `GET /healthcheck` returns `200 OK` when both
  `check_database()` and `check_config()` pass (`CTFd/views.py:528` and
  `CTFd/utils/health.py`). This is what our `docker compose healthcheck`
  uses.
- **Secret key**: `.ctfd_secret_key` file or `SECRET_KEY` env var —
  required when `WORKERS > 1` (entrypoint enforces this). We keep
  `WORKERS=1` **and** set `SECRET_KEY` so the image is unambiguously
  safe.
- **Uploads**: no app-level size cap in 3.8.9 (only `MAX_CONTENT_LENGTH`
  if set on Flask; we don't). See `CTFd/utils/validators.py` and
  `CTFd/api/v1/files.py` — no `max_size` argument in `upload_file(...)`
  and no `MAX_FILE_SIZE` constant. **Recommendation:** enforce
  size limits at the router/proxy (`client_max_body_size` / platform
  request-size setting) and rely on the challenge-upload directory being
  writable only by the `ctfd` user (which it is in the image).
- **Migrations**: `flask db upgrade` runs at startup (entrypoint). Safe
  against upgrades.
- **Rate limiting** built-in (login/register/reset password defaults are
  sensible for 20-30 users) — see `CTFd/config.py`.

## Decision

**Do not deploy this project to Northflank under the stated ৳0 constraint.**

- **Option A** (preferred by the spec if cost is negotiable): deploy to
  **Render** (verified: 2026-12-01 "no credit card required" free path),
  or to a home/edu server. Use the *same* compose file (it's
  container-agnostic) — only the router/domain and volume backend change.
- **Option B** (strict ৳0, no card, no VPS): **this repo as-is** — a local
  Docker Compose stack (127.0.0.1 only) behind a single always-on host
  (e.g. a club-controlled machine) that serves the platform over LAN or
  via any free router. Persistence = the named Docker volume + the
  nightly backup script to the club's storage.
- **Option C** (Northflank when a card + small budget is acceptable):
  `ctfd-northflank/` is already structured so that deploying to Northflank
  means: (1) add a card, (2) create a service from the `ctfd/ctfd:3.8.9`
  image, (3) attach a ReadWriteOnce volume on `/data`, (4) map the env
  vars from `docker-compose.yml`. No code change needed.

### Northflank-specific deployment notes (only if a card is added later)

These are documented **for completeness, not executed** — no
Northflank account was created and no resource was provisioned:

1. **Resource plan**: `nf-compute-20` (0.2 vCPU / 512 MB, $5.40/mo).
2. **Volume**: ReadWriteOnce, NVMe (`nvme` storage class), minimum 5 GiB
   for a 20-30 user CTF (db + moderate uploads); 20 GiB for heavier
   challenge artifact hosting. Attach container mount path **`/data`**.
3. **Env vars** (identical to `docker-compose.yml`):
   `SECRET_KEY` (secret), `DATABASE_URL=sqlite:////data/ctfd.db`,
   `UPLOAD_FOLDER=/data/uploads`, `LOG_FOLDER=/data/logs`,
   `WORKERS=1`, `REVERSE_PROXY=true`, `TRUSTED_HOSTS=<your-app.code.run>`,
   `SAFE_MODE=true`.
4. **Port**: expose `8000/tcp`; Northflank's proxy terminates TLS and
   injects `X-Forwarded-Proto/Host/For` — the `REVERSE_PROXY=true` setting
   makes CTFd trust them.
5. **Healthcheck**: `GET /healthcheck` with `start_period=60s`,
   `interval=30s`, `retries=6`, `timeout=8s`.
6. **Restart policy**: Northflank services restart by default ("deploy a
   service continuously" semantics); no additional setting needed.
7. **Never** expose the SQLite path (`/data/ctfd.db`) on a routable port —
   CTFd's gunicorn is the only listener and it serves HTTP API + UI.

## What this repo does deliver (and proves)

- A local, reproducible, **single-container** CTFd deployment using
  SQLite (no Redis, no Mysql), filesystem cache, official `ctfd/ctfd:3.8.9`
  image, non-root UID 1001, single named volume for all state, public
  binding disabled (`127.0.0.1:8000`), healthcheck, secrets via `.env`,
  backup/restore with SHA-256 integrity checks, 7-set retention.
- A decision trail that the ৳0 Northflank plan is not achievable as of
  2026-12-01, with primary-source links and cost math.

## Reproduce the Northflank research

```bash
# Verify the facts in this report against Northflank live pages (no card, no signup):
fetch https://northflank.com/pricing                                            # pricing + card requirement
fetch https://northflank.com/docs/v1/application/billing/pricing-on-northflank  # card requirement (docs)
fetch https://northflank.com/docs/v1/application/billing/add-a-card             # card docs
fetch https://northflank.com/docs/v1/application/billing/resource-plans-and-quotas  # plan IDs + prices
fetch https://northflank.com/docs/v1/application/databases-and-persistence/add-a-volume  # volume pricing/limits
```

## Revision 3 — accepted Northflank deployment (current)

**Trigger:** a payment method was added to Northflank, removing the
no-card/৳0 blocker. The organiser explicitly chose Northflank for the CTFd
platform.

**Architecture actually implemented:**

| Concern | Decision |
|---|---|
| Compute | Northflank service built from this Git repository with `Dockerfile` |
| Port | Container `8000`, HTTP health check `/healthcheck`, platform TLS |
| Database | TiDB Cloud Serverless, dedicated `ctfd` database, TLS with pinned CA |
| Redis | None |
| Northflank DB addon | None |
| Persistent volume | None — uploads/logs are ephemeral by design |
| Challenge artifacts | Google Drive links in challenge descriptions |
| Web challenges | Separate Vercel projects, linked from CTFd |
| Schema init | `db.create_all()` + Alembic stamp `48d8250d19bd` on first boot |
| Backups | Database-only (`-SkipUploads` / `SKIP_UPLOADS=1`) |

**Cost (2026-12-01, re-verify before deploying):**

| Item | Monthly |
|---|---|
| Northflank 0.2 vCPU / 512 MB (recommended) | ≈$5.40 |
| Northflank 0.1 vCPU / 256 MB (tight) | ≈$2.70 |
| Persistent volume | $0 (not used) |
| TiDB free tier / Vercel / Google Drive | $0 within limits |

These are listed compute prices before any Northflank free allowance, which may
offset some or all of the charge. Verify the billing page after the first
deploy.

**Corrections to earlier sections of this report:**

- "Do not deploy this project to Northflank" is **void**; Northflank is the
  target.
- The SQLite/`/data/ctfd.db` notes describe an abandoned design. The current
  repository uses **TiDB** via `DATABASE_URL`, with the CA at
  `/opt/ctfd-ca/tidb-ca.pem`.
- A Northflank volume is **not** required. Uploads are intentionally ephemeral;
  challenge files belong on Google Drive.
- The ৳0 constraint no longer applies. Compute is paid; the card requirement is
  satisfied.

**Operational status:** the image has **not** been built locally (no Docker on
the build machine), and no Northflank service has been deployed. See
[verification.md](verification.md) for exactly what was and was not tested.

