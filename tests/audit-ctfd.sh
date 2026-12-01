#!/usr/bin/env bash
# Deployment audit for the standalone Render CTFd image.
#
#   bash tests/audit-ctfd.sh
#
# Verifies fail-closed environment validation, Render PORT handling, image
# contents and the absence of the old combined services. No database is needed
# for these checks.
set -uo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-icsc-ctfd:test}"
ART=tests/.artifacts
mkdir -p "$ART"

BASE_ENV=(
  -e SECRET_KEY=audit-secret-key
  -e DATABASE_URL='mysql+pymysql://user:pass@127.0.0.1:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem'
  -e TRUSTED_HOSTS=example.onrender.com,127.0.0.1
)

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n      -> %s\n' "$1" "${2:-}"; failures=$((failures + 1)); }

# expect_startup_failure <label> <expected message> [extra docker args...]
expect_startup_failure() {
  local label="$1" needle="$2"
  shift 2
  local out rc
  out=$(docker run --rm "$@" "$IMAGE" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    fail "$label" "container started successfully (expected a refusal)"
  elif ! grep -q "$needle" <<<"$out"; then
    fail "$label" "exited $rc but message lacked '$needle': $(tail -2 <<<"$out")"
  else
    pass "$label"
  fi
}

echo "==> startup validation (fails closed)"
expect_startup_failure "missing SECRET_KEY is refused" "SECRET_KEY is not set" \
  -e DATABASE_URL='mysql+pymysql://u:p@h:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem' \
  -e TRUSTED_HOSTS=127.0.0.1
expect_startup_failure "missing DATABASE_URL is refused" "DATABASE_URL is not set" \
  -e SECRET_KEY=k -e TRUSTED_HOSTS=127.0.0.1
expect_startup_failure "missing TRUSTED_HOSTS is refused" "TRUSTED_HOSTS is not set" \
  -e SECRET_KEY=k \
  -e DATABASE_URL='mysql+pymysql://u:p@h:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem' \
  -e TRUSTED_HOSTS=
expect_startup_failure "a non-MySQL DATABASE_URL is refused" "must use mysql+pymysql://" \
  -e SECRET_KEY=k -e TRUSTED_HOSTS=127.0.0.1 \
  -e DATABASE_URL='postgresql://u:p@h:5432/ctfd'
expect_startup_failure "a MySQL URL without ssl_ca is refused" "must include ssl_ca=" \
  -e SECRET_KEY=k -e TRUSTED_HOSTS=127.0.0.1 \
  -e DATABASE_URL='mysql+pymysql://u:p@h:4000/ctfd'
expect_startup_failure "a missing ssl_ca file is refused" "ssl_ca file not found" \
  -e SECRET_KEY=k -e TRUSTED_HOSTS=127.0.0.1 \
  -e DATABASE_URL='mysql+pymysql://u:p@h:4000/ctfd?ssl_ca=/no/such/ca.pem'
expect_startup_failure "a wildcard TRUSTED_HOSTS is refused" "must not contain a wildcard" \
  "${BASE_ENV[@]}" -e TRUSTED_HOSTS='*.onrender.com,127.0.0.1'
expect_startup_failure "a non-numeric PORT is refused" "PORT must be numeric" \
  "${BASE_ENV[@]}" -e PORT=abc
expect_startup_failure "an out-of-range PORT is refused" "PORT out of range" \
  "${BASE_ENV[@]}" -e PORT=0
expect_startup_failure "a Render-reserved PORT is refused" "reserved by Render" \
  "${BASE_ENV[@]}" -e PORT=19099

echo "==> image contents"
if docker run --rm --entrypoint sh "$IMAGE" -c '
    set -e
    test -f /opt/ctfd-ca/tidb-ca.pem
    test -f /opt/ctfd-bootstrap/bootstrap.py
    test -f /usr/local/bin/ctfd-render-entrypoint.sh
    test -f /opt/render-ctfd/render_wsgi.py
    test -f /opt/render-ctfd/healthcheck.py
    test ! -e /opt/CTFd/.env
    for bin in nginx supervisord jupyter redis-server postgres; do
        if command -v "$bin" >/dev/null 2>&1; then
            echo "unexpected service binary: $bin" >&2
            exit 1
        fi
    done
    if find /opt/render-ctfd /opt/ctfd-bootstrap \
            \( -name "*.pyc" -o -name "__pycache__" \) -print -quit | grep -q .; then
        echo "stray bytecode" >&2
        exit 1
    fi
    for f in /usr/local/bin/ctfd-render-entrypoint.sh \
             /opt/render-ctfd/render_wsgi.py /opt/render-ctfd/healthcheck.py; do
        if grep -q "$(printf "\r")" "$f"; then
            echo "CRLF in $f" >&2
            exit 1
        fi
    done
' >"$ART/image-check-ctfd.log" 2>&1; then
  pass "CA, bootstrap, entrypoint and health wrapper are present; no old services or bytecode"
else
  fail "image hygiene" "$(tail -3 "$ART/image-check-ctfd.log")"
fi

if docker run --rm --entrypoint sh "$IMAGE" -c '
    set -e
    ! grep -q "10000" /usr/local/bin/ctfd-render-entrypoint.sh
    grep -q "0.0.0.0:\${PORT}" /usr/local/bin/ctfd-render-entrypoint.sh
    grep -q "/healthz" /opt/render-ctfd/render_wsgi.py
    grep -q "503 Service Unavailable" /opt/render-ctfd/render_wsgi.py
    grep -q "PORT" /opt/render-ctfd/healthcheck.py
' >"$ART/port-check-ctfd.log" 2>&1; then
  pass "entrypoint binds the injected PORT and /healthz implements 503 semantics"
else
  fail "PORT/health implementation" "$(tail -3 "$ART/port-check-ctfd.log")"
fi

echo "==> repository configuration"
if grep -q 'FROM ctfd/ctfd:3.8.9@sha256:' Dockerfile.render-ctfd \
   && grep -q 'Dockerfile.render-ctfd' render.yaml \
   && grep -q 'branch: main' render.yaml \
   && grep -q 'healthCheckPath: /healthz' render.yaml \
   && ! grep -q 'key: PORT' render.yaml \
   && ! grep -q '^ *disk:' render.yaml; then
  pass "render.yaml selects the standalone Dockerfile, main branch, /healthz and no disk"
else
  fail "render.yaml" "standalone Render settings are incomplete"
fi

if grep -qx '.env' .dockerignore; then
  pass ".dockerignore keeps .env out of the image"
else
  fail ".dockerignore" ".env is not ignored"
fi

echo
if [ "$failures" -ne 0 ]; then
  echo "${failures} audit check(s) failed"
  exit 1
fi
echo "ALL STANDALONE AUDIT CHECKS PASSED"
