#!/usr/bin/env bash
# tests/test-apache-deny-hidden.sh
#
# apache/osc-deny-hidden.conf must answer 403 for .git/ content and dotfiles
# (including .commit-info.json) and keep serving normal files and .well-known/.
# Needs a running Docker daemon; it starts php:8.3-apache with the real conf and
# a fixture docroot that has the same layout as a cloned app.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$SCRIPT_DIR/../apache/osc-deny-hidden.conf"
PORT="${TEST_PORT:-18089}"
FAILURES=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

TMP="$(mktemp -d)"
NAME="php-runner-deny-hidden-$$"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT

mkdir -p "$TMP/app/.git" "$TMP/app/.well-known" "$TMP/app/sub/.git"
echo '<?php echo "ok";' > "$TMP/app/index.php"
echo 'secret-config' > "$TMP/app/.git/config"
echo 'nested' > "$TMP/app/sub/.git/config"
echo '{"sha":"abc"}' > "$TMP/app/.commit-info.json"
echo 'DB=1' > "$TMP/app/.env"
echo 'visible' > "$TMP/app/.well-known/security.txt"
echo 'public' > "$TMP/app/readme.txt"
chmod -R a+rX "$TMP"

docker run -d --name "$NAME" -p "$PORT:80" \
  -v "$TMP/app:/var/www/html:ro" \
  -v "$CONF:/etc/apache2/conf-available/osc-deny-hidden.conf:ro" \
  php:8.3-apache bash -c 'a2enconf osc-deny-hidden >/dev/null && exec apache2-foreground' >/dev/null || { fail "could not start container"; exit 1; }

for _ in $(seq 1 30); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/index.php")" = "200" ] && break
  sleep 1
done

check() { # path expected
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT$1")
  if [ "$code" = "$2" ]; then pass "$1 -> $2"; else fail "$1 -> $code (expected $2)"; fi
}

check /index.php 200
check /readme.txt 200
check /.well-known/security.txt 200
check /.git/config 403
check /.git/ 403
check /sub/.git/config 403
check /.commit-info.json 403
check /.env 403

[ "$FAILURES" -eq 0 ] && echo "All tests passed" || { echo "$FAILURES test(s) failed"; exit 1; }
