#!/usr/bin/env bash
# Deployment audit for the combined Render image.
#
#   bash tests/audit.sh
#
# Verifies the things that are cheap to get wrong and expensive to discover on
# Render: fail-closed environment validation, PORT handling, image hygiene and
# the shutdown budget. No database is required for the startup checks.
set -uo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-icsc-combined:test}"
ART=tests/.artifacts
mkdir -p "$ART"

BASE_ENV=(
  -e SECRET_KEY=audit-secret-key
  -e DATABASE_URL=mysql+pymysql://user:pass@127.0.0.1:4000/ctfd
  -e JUPYTER_TOKEN=audit-token
  -e TRUSTED_HOSTS=example.onrender.com,127.0.0.1
)

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n      -> %s\n' "$1" "${2:-}"; failures=$((failures + 1)); }

# expect_startup_failure <label> <expected message> [extra docker -e/-… args...]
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
  -e DATABASE_URL=mysql+pymysql://u:p@h:4000/ctfd -e JUPYTER_TOKEN=t -e TRUSTED_HOSTS=127.0.0.1
expect_startup_failure "missing DATABASE_URL is refused" "DATABASE_URL is not set" \
  -e SECRET_KEY=k -e JUPYTER_TOKEN=t -e TRUSTED_HOSTS=127.0.0.1
expect_startup_failure "missing JUPYTER_TOKEN is refused" "JUPYTER_TOKEN is not set" \
  -e SECRET_KEY=k -e DATABASE_URL=mysql+pymysql://u:p@h:4000/ctfd -e TRUSTED_HOSTS=127.0.0.1
expect_startup_failure "missing TRUSTED_HOSTS is refused" "TRUSTED_HOSTS is not set" \
  -e SECRET_KEY=k -e DATABASE_URL=mysql+pymysql://u:p@h:4000/ctfd -e JUPYTER_TOKEN=t \
  -e TRUSTED_HOSTS=
expect_startup_failure "TRUSTED_HOSTS without 127.0.0.1 is refused" "must include 127.0.0.1" \
  -e SECRET_KEY=k -e DATABASE_URL=mysql+pymysql://u:p@h:4000/ctfd -e JUPYTER_TOKEN=t \
  -e TRUSTED_HOSTS=example.onrender.com
expect_startup_failure "a Render-reserved PORT is refused" "reserved by Render" \
  "${BASE_ENV[@]}" -e PORT=19099
expect_startup_failure "a non-numeric PORT is refused" "PORT must be numeric" \
  "${BASE_ENV[@]}" -e PORT=abc

echo "==> image contents"
if docker run --rm --entrypoint sh "$IMAGE" -c '
    set -e
    test ! -e /opt/CTFd/.env
    test ! -d /opt/render/tests
    test ! -d /opt/render/docs
    test ! -d /opt/CTFd/.git
    test ! -d /opt/CTFd/.freebuff
    ! find / -xdev \( -name ".env" -o -name ".env.*" -o -name ".freebuff" \) -print -quit | grep -q .
    test -z "$(find /opt/render /opt/CTFd /opt/ctfd-bootstrap -name "*.pyc" -o \
              -name "__pycache__" -print -quit)"
    test -f /opt/ctfd-ca/tidb-ca.pem
    test -f /opt/ctfd-bootstrap/bootstrap.py
' >"$ART/image-check.log" 2>&1; then
  pass "no .env files, agent metadata, tests/docs or stray bytecode in the image"
else
  fail "image hygiene" "$(tail -3 "$ART/image-check.log")"
fi

if docker run --rm --entrypoint sh "$IMAGE" -c '
    set -e
    for f in /opt/render/*.sh /opt/render/*.py /opt/render/*.template \
             /etc/supervisor/supervisord.conf; do
        if grep -q "$(printf "\r")" "$f"; then echo "CRLF in $f"; exit 1; fi
    done
' >"$ART/crlf-check.log" 2>&1; then
  pass "all entrypoint scripts and configs use LF line endings"
else
  fail "line endings" "$(tail -3 "$ART/crlf-check.log")"
fi

echo "==> shutdown budget"
budget=$(docker run --rm --entrypoint sh "$IMAGE" -c '
    awk -F= "/^stopwaitsecs=/ { sum += \$2 } END { print sum }" \
        /etc/supervisor/supervisord.conf
')
if [ -n "$budget" ] && [ "$budget" -le 40 ]; then
  pass "worst-case supervisord stop budget is ${budget}s (Render allows 45s)"
else
  fail "shutdown budget" "computed '${budget}s', expected <= 40s"
fi

echo "==> PORT templating"
rendered=$(docker run --rm --entrypoint sh "$IMAGE" -c '
    PORT=18765 envsubst "\$PORT" < /opt/render/nginx.conf.template
' 2>/dev/null)
if grep -q "listen 18765 default_server" <<<"$rendered" \
   && ! grep -q 'listen $PORT' <<<"$rendered"; then
  pass "nginx listens on the PORT provided at runtime"
else
  fail "PORT templating" "listen line not substituted"
fi

echo
if [ "$failures" -ne 0 ]; then
  echo "${failures} audit check(s) failed"
  exit 1
fi
echo "ALL AUDIT CHECKS PASSED"
