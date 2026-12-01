# Security guide

This is a club-scale CTF, not a bank. Still, a CTF handles credentials, flags,
user emails and uploaded files, and it is often exposed to the public internet
for a few days. Treat it accordingly.

## 1. Immediate action: rotate the exposed TiDB password

The TiDB connection string, including the password, was pasted into the chat
during setup. Treat it as compromised.

1. TiDB Cloud console → your cluster → **Connect** / **Security** →
   reset the `root` password (or create a new SQL user).
2. Update `DATABASE_URL` in the **Northflank service secrets** and the
   **Render service secret** (and in `.env` if you also run the local stack).
   Percent-encode reserved characters.
3. Redeploy the Northflank/Render service (or `docker compose up -d
   --force-recreate ctfd` locally).
4. Confirm `/healthcheck` (Northflank) or `/healthz` (Render) is green and the
   old password no longer works.
5. If the package was copied anywhere, remove `.env` from those copies.

Rotating the password does **not** change data.

## 2. Secrets inventory

| Secret | Where it lives | Rotation effect |
|---|---|---|
| TiDB password | Northflank secret, Render secret, and local `.env` only | Reconnect; no data loss |
| `SECRET_KEY` | Northflank secret, Render secret, and local `.env` only | All sessions invalidated; users log in again |
| Admin password | TiDB (hashed) | Change in CTFd admin UI |
| CA certificate | `config/tidb-ca.pem` (public, not secret) | Rebuild image + redeploy if the CA changes |

Rules:

- `.env` is gitignored; never commit it, never paste it into tickets/chat.
- On Northflank, put `SECRET_KEY` and `DATABASE_URL` in **service secrets**,
  not plain environment variables, and never in build args. On Render, mark
  `DATABASE_URL` as a secret (`sync: false`) and let the Blueprint generate
  `SECRET_KEY`.
- Never bake secrets into a Docker image or compose file.
- Do not put the password in a command line (the backup scripts deliberately
  use a mode-0600 temp config file instead of `-p<password>`).
- Keep a copy of `SECRET_KEY` in a password manager. Losing it while keeping
  the database does not lose data, but it logs everyone out and can break
  features that depend on it (e.g. signed tokens).
- Restrict `.env` permissions (`chmod 600 .env`; on Windows, keep it out of
  synced/shared folders).

## 3. Transport security

- TiDB requires TLS. The app verifies the server certificate against the
  pinned ISRG Root X1 CA. A wrong CA fails with `CERTIFICATE_VERIFY_FAILED`
  (verified).
- Never remove `ssl_ca` from `DATABASE_URL`. Without it, PyMySQL does not
  verify the server certificate; TiDB would also reject an insecure transport.
- Public client traffic must be HTTPS. On Northflank, the platform terminates
  TLS and forwards to port 8000. On Render, the edge terminates TLS and
  forwards to the injected `$PORT`. For the local stack, CTFd listens on
  `127.0.0.1:8000` only and a reverse proxy terminates TLS.
- Northflank uses `REVERSE_PROXY=true`; the standalone Render image uses
  `REVERSE_PROXY=1,1,1,0,0` (one trusted edge layer for client IP, scheme and
  host; forwarded port/prefix are not trusted). Do not chain untrusted proxies
  in front of either. Keep `TRUSTED_HOSTS` exact; the Render entrypoint appends
  `RENDER_EXTERNAL_HOSTNAME`, and wildcards are rejected.

## 4. Network exposure

- On Northflank, expose only the CTFd HTTP port 8000 to the platform proxy.
  On Render, expose only the injected `$PORT`; do not add a public TCP port for
  TiDB or any sidecar.
- No persistent volume is attached to the standalone Render service (and none
  to Northflank). Uploads/logs are lost on redeploy by design; challenge files
  live on Google Drive. The legacy combined Render service uses `/data`; that
  is separate from the active standalone deployment.
- Do not expose TiDB port 4000 publicly; only CTFd needs it. If the cluster
  supports IP allow-listing, allow only Northflank's egress addresses (or leave
  the Serverless endpoint on its default public TLS-only access).
- For the local stack, compose publishes `127.0.0.1:8000:8000`. Do not change
  it to `0.0.0.0`.
- Close any local reverse proxy's HTTP port or redirect it to HTTPS.
- The setup page (`/setup`) is unauthenticated until the first admin exists.
  Complete setup before announcing the URL.
- Google Drive links are outside CTFd's access control. Any player can reshare
  them; never put flags, solutions or private data there.

## 5. Container hardening

Already applied:

- Official `ctfd/ctfd:3.8.9` image; runs as **UID 1001**, not root.
- In the Northflank and standalone Render images, the CA and bootstrap script
  are **baked in** and read-only at runtime (no secret is included; the CA is
  public).
- In the local compose stack, the CA and bootstrap script are mounted
  **read-only**.
- No Docker socket, no host network, no privileged mode.
- Northflank resource limits (recommended 0.2 vCPU / 512 MB) limit accidental
  denial-of-service from the app itself.
- One application container, minimising attack surface.
- Northflank provides platform TLS, health checks and restart-on-failure.

Recommended additions:

- The standalone Render image is already pinned by digest
  (`ctfd/ctfd@sha256:...`); consider the same for the Northflank image.
- Run the container with a read-only root filesystem if you can identify all
  writable paths (CTFd writes `.data` and logs; this would need extra tmpfs or
  volume mounts).
- Drop all Linux capabilities (CTFd needs none beyond networking).
- Keep the host OS and Docker Desktop patched when running locally.
- Do not install extra packages in the CTFd image; rebuild if you must.

## 6. Database security

- The stack currently authenticates as the cluster's `root` SQL user because
  the connection string was provided that way. **Least privilege is not
  satisfied.** If TiDB Cloud lets you create a dedicated user, grant it rights
  only on the `ctfd` database and switch `DATABASE_URL`.
- The `ctfd` database is dedicated; do not reuse it for other apps.
- TLS is mandatory and verified (see above).
- Backups contain password hashes, user emails, flags/solutions and the audit
  log. Treat `.sql` files as sensitive: encrypt at rest, restrict access,
  delete after copying offsite.
- Never run `foreign_key_checks=0` in normal operation; TiDB enforces FKs and
  CTFd relies on cascade rules for cleanup.
- Rotate the DB password on any suspected leak and after the event.

## 7. CTFd application settings

- Create the admin account immediately; use a unique, long password.
- Put admin accounts behind strong passwords; do not share one admin login.
- Enable registration only when needed; prefer email verification if you have
  SMTP, otherwise close registration after sign-up and use team invite flows.
- Use CTFd's built-in rate limiting (enabled by default for login, register,
  password reset). Do not disable it.
- Keep `SAFE_MODE=true` (disables `/debug`).
- Set the CTF name/description/theme; do not enable HTML injection from
  untrusted users.
- Review **Admin → Config → Security** and the scoreboard visibility settings
  for your event rules.
- Remove or rotate test challenges/accounts before the event.

## 8. Challenge files and web challenges

- **Do not upload artifacts to CTFd on Northflank.** There is no persistent
  volume, so they would vanish on redeploy. Host them on Google Drive and link
  them from the challenge description.
- A Drive link is a public URL once shared. It is **not** gated by CTFd; any
  player can reshare it. Never place flags, solutions or private data on Drive.
- Verify every Drive link in an incognito window before the event; check that
  "Anyone with the link" is still set and the file has not been moved.
- Warn players about Drive's large-file virus-scan warning and document the
  "Download anyway" step.
- For web challenges on Vercel, keep the source repository private or keep the
  flag in Vercel environment variables. A public repo containing the flag is a
  solved challenge.
- Use one Vercel project per web challenge so it can be redeployed or taken
  down independently; watch free-tier bandwidth/function limits.
- If you do use the local stack, uploads live on the `ctfd-data` volume.
  Restrict host access and back them up as sensitive data.

## 9. Monitoring and logging

- `/healthcheck` is the liveness/DB probe; Northflank uses it, and you can
  also check it externally.
- On Northflank, use the service **Logs** view. Locally, `docker compose logs
  -f ctfd`; logs are on the volume.
- Watch for: repeated 401/403s (credential stuffing), 500s after config
  changes, TiDB RU/storage alerts, Vercel bandwidth/functions, and Drive quota
  or sharing changes.
- Keep the TiDB console's email alerts enabled (free tier includes basic
  monitoring).
- Do not log secrets. The backup scripts keep credentials out of argv; ensure
  any wrapper you add does the same.

## 10. Incident response

If you suspect compromise:

1. **Contain:** pause the Northflank service (or stop the local container) and,
   if public, take the domain offline.
2. **Rotate:** TiDB password, `SECRET_KEY`, all admin passwords, and any Vercel
   or Google credentials.
3. **Preserve:** copy the TiDB dump, Northflank logs, local uploads archive if
   any, and the current environment/secret names (not values) before changing
   anything.
4. **Assess:** inspect CTFd's audit log (Admin → Config → Audit Log), recent
   users/logins, new admins, modified challenges/flags.
5. **Recover:** restore from the newest verified database backup; redeploy a
   known-good Git commit. Do not reuse a possibly backdoored uploads set
   without review.
6. **Notify:** event organisers and affected participants; if emails were
   exposed, tell them plainly.
7. **Post-mortem:** write down how it happened and what you changed.

## 11. Pre-event checklist

- [ ] Exposed TiDB password rotated; Northflank secret and `.env` updated.
- [ ] `.env` not in Git, not in shared folders, permissions restricted.
- [ ] `SECRET_KEY` stored in Northflank secrets and a password manager.
- [ ] `TRUSTED_HOSTS` set to the exact public host; no wildcard.
- [ ] Northflank exposes only port 8000; no volume or DB addon attached.
- [ ] Platform HTTPS works; local proxy (if used) redirects HTTP to HTTPS.
- [ ] `/setup` completed; admin password strong.
- [ ] Rate limits enabled; registration mode intentional.
- [ ] Every Drive artifact link opens in incognito; sharing is intentional.
- [ ] Every Vercel challenge is reachable; flags are not in public repos.
- [ ] Database-only backup taken and **test-restored** into a scratch database.
- [ ] Offsite copy of the backup verified by hash.
- [ ] TiDB alerts enabled; Vercel/Drive quotas checked.
- [ ] Image tag or Git commit recorded for rollback.
- [ ] Incident contacts and rollback steps written down.
