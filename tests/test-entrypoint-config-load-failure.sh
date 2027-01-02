#!/usr/bin/env bash
# tests/test-entrypoint-config-load-failure.sh
#
# Behavioural tests for the CONFIG_SVC config-load block in
# scripts/docker-entrypoint.sh (between the "BEGIN config-load" and
# "END config-load" markers).
#
# The real block is extracted from the entrypoint and run under `set -e`
# (as in the entrypoint) with stub `osc`, `timeout`, `sleep`, `node` and
# `exec` so nothing is re-implemented in the test. Contract:
#   - timeout (124), non-zero exit, or non-empty stdout without valid
#     `export` lines  -> [CONFIG] ERROR + loading-server failed state
#     (exec node /runner/loading-server.js error-page.html failed), and the
#     script never reaches the docroot/build phase
#   - auth failures print the update-my-app-config hint and are not retried
#   - not-found failures are not retried
#   - transient failures are retried (7 attempts, waits 5/10/20/40/60, 240 s
#     cap) and can then succeed
#   - empty store (exit 0, empty stdout) is NOT a failure
#   - valid exports are eval'ed
#   - no CONFIG_SVC / no OSC_ACCESS_TOKEN -> block is skipped

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

block=$(awk '/^# BEGIN config-load/,/^# END config-load/' "$ENTRYPOINT")
if [ -z "$block" ]; then
  echo "FAIL: could not extract config-load block from $ENTRYPOINT"
  exit 1
fi

SB=$(mktemp -d)
export SB
mkdir -p "$SB/bin"
# The entrypoint calls the CLI by absolute path; point it at the stub.
printf '%s\n' "$block" | sed "s#/usr/local/bin/osc#$SB/bin/osc#g" > "$SB/block.sh"
grep -q "$SB/bin/osc" "$SB/block.sh" || { echo "FAIL: CLI call not found in config-load block"; exit 1; }

# CLI stub: n-th call reads call<n>.exit / call<n>.out / call<n>.err
cat > "$SB/bin/osc" <<'EOF'
#!/bin/bash
n=$(cat "$SB/count" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$SB/count"
[ -f "$SB/call$n.out" ] && cat "$SB/call$n.out"
[ -f "$SB/call$n.err" ] && cat "$SB/call$n.err" >&2
code=0
[ -f "$SB/call$n.exit" ] && code=$(cat "$SB/call$n.exit")
exit "$code"
EOF
# timeout stub: drop the duration, run the command
cat > "$SB/bin/timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
# Fake clock shared by the `date` and `sleep` stubs: sleep advances it.
cat > "$SB/bin/sleep" <<'EOF'
#!/bin/bash
echo "$@" >> "$SB/sleeps"
echo $(( $(cat "$SB/clock") + $1 )) > "$SB/clock"
exit 0
EOF
cat > "$SB/bin/date" <<'EOF'
#!/bin/bash
if [ "$1" = "+%s" ]; then cat "$SB/clock"; exit 0; fi
exec /bin/date "$@"
EOF
cat > "$SB/bin/node" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$SB/bin/"*

# Harness: runs the block under set -e; `exec` is a function so the failed
# state is observable; REACHED_DOCROOT proves the build phase was reached.
cat > "$SB/harness.sh" <<'EOF'
#!/bin/bash
set -e
sleep 30 &
LOADING_PID=$!
export PATH="$SB/bin:$PATH"
OSAAS_CLI_VERSION=1.2.3
trap 'kill $LOADING_PID 2>/dev/null || true; echo TRAP_FIRED' EXIT
exec() { echo "EXEC_FAILED_STATE: $*"; trap - EXIT; kill $LOADING_PID 2>/dev/null || true; exit 42; }
source "$SB/block.sh"
echo "REACHED_DOCROOT"
echo "FOO=${FOO:-unset}"
trap - EXIT
kill $LOADING_PID 2>/dev/null || true
EOF

# run_case <name> ; env CONFIG_SVC / OSC_ACCESS_TOKEN come from caller
reset() { rm -f "$SB"/call* "$SB/count" "$SB/sleeps"; echo 1000000 > "$SB/clock"; }
run() {
  OUT=$(CONFIG_SVC="${CONFIG_SVC-mystore}" OSC_ACCESS_TOKEN="${OSC_ACCESS_TOKEN-tok}" \
    bash "$SB/harness.sh" 2>&1)
  CODE=$?
  CALLS=$(cat "$SB/count" 2>/dev/null || echo 0)
  SLEEPS=""
  [ -f "$SB/sleeps" ] && SLEEPS=$(tr '\n' ' ' < "$SB/sleeps" | sed 's/ $//')
  ELAPSED=$(( $(cat "$SB/clock") - 1000000 ))
}
expect_failed_state() {
  local name="$1"
  if [ "$CODE" -eq 42 ] && echo "$OUT" | grep -q 'EXEC_FAILED_STATE: node /runner/loading-server.js error-page.html failed' \
     && echo "$OUT" | grep -q '\[CONFIG\] ERROR' && ! echo "$OUT" | grep -q REACHED_DOCROOT; then
    pass "$name: [CONFIG] ERROR + failed state, build phase not reached"
  else
    fail "$name: expected failed state (code=$CODE)"; echo "$OUT"
  fi
}

# 1. non-zero exit, transient: retried 7 times (A4 window) then failed state
reset; for i in 1 2 3 4 5 6 7; do echo 1 > "$SB/call$i.exit"; echo "connection reset" > "$SB/call$i.err"; done
run
expect_failed_state "non-zero exit"
[ "$CALLS" -eq 7 ] && pass "non-zero exit: 7 attempts" || fail "non-zero exit: expected 7 attempts, got $CALLS"
[ "$SLEEPS" = "5 10 20 40 60 60" ] && pass "non-zero exit: waits 5/10/20/40/60/60" || fail "backoff sleeps wrong: '$SLEEPS'"
echo "$OUT" | grep -q "(attempt 1/7: exit code 1) - retrying in 5s" && pass "warning shows attempt n/7 and wait" || fail "warning format"

# 2. timeout (124)
reset; for i in 1 2 3 4 5 6 7; do echo 124 > "$SB/call$i.exit"; done
run
expect_failed_state "timeout"
echo "$OUT" | grep -q 'timed out after 60s' && pass "timeout: reason names the timeout" || fail "timeout: reason missing"

# 3. garbled stdout, exit 0
reset; for i in 1 2 3 4 5 6 7; do echo "something went wrong" > "$SB/call$i.out"; done
run
expect_failed_state "no valid exports"
[ "$CALLS" -eq 7 ] && pass "no valid exports: retried to 7 attempts" || fail "no valid exports: attempts=$CALLS"

# 4. auth failure: hint printed, no retry
reset; echo 1 > "$SB/call1.exit"; echo "Error: token expired" > "$SB/call1.err"
run
expect_failed_state "auth failure"
echo "$OUT" | grep -q "update-my-app-config" && pass "auth failure: update-my-app-config hint printed" || fail "auth failure: hint missing"
[ "$CALLS" -eq 1 ] && pass "auth failure: not retried" || fail "auth failure: attempts=$CALLS"

# 5. not found: no retry, no hint
reset; echo 1 > "$SB/call1.exit"; echo "Error: instance not found" > "$SB/call1.err"
run
expect_failed_state "not found"
[ "$CALLS" -eq 1 ] && pass "not found: not retried" || fail "not found: attempts=$CALLS"
echo "$OUT" | grep -q "update-my-app-config" && fail "not found: hint should not print" || pass "not found: no token hint"

# 6. transient failure then success (passing path)
reset; echo 1 > "$SB/call1.exit"; echo "ECONNRESET" > "$SB/call1.err"
echo "export FOO=bar" > "$SB/call2.out"
run
if [ "$CODE" -eq 0 ] && echo "$OUT" | grep -q REACHED_DOCROOT && echo "$OUT" | grep -q 'FOO=bar' \
   && [ "$CALLS" -eq 2 ]; then
  pass "transient failure then success: continues with exports loaded"
else
  fail "transient then success (code=$CODE calls=$CALLS)"; echo "$OUT"
fi

# 6b. permanent signatures: one attempt, no wait, failed state
for sig in "Authorization token expired" "Unauthorized" "HTTP 401" "Config store not found" "HTTP 404"; do
  reset; echo 1 > "$SB/call1.exit"; echo "$sig" > "$SB/call1.err"
  run
  if [ "$CODE" -eq 42 ] && [ "$CALLS" -eq 1 ] && [ -z "$SLEEPS" ]; then
    pass "permanent '$sig': one attempt, no wait, failed state"
  else
    fail "permanent '$sig' (code=$CODE calls=$CALLS sleeps='$SLEEPS')"
  fi
done

# 6c. 5xx on three attempts, then recovers: app starts with config loaded
reset; for i in 1 2 3; do echo 1 > "$SB/call$i.exit"; echo "HTTP 503 Service Unavailable" > "$SB/call$i.err"; done
echo "export FOO=bar" > "$SB/call4.out"
run
if [ "$CODE" -eq 0 ] && echo "$OUT" | grep -q REACHED_DOCROOT && echo "$OUT" | grep -q 'FOO=bar' \
   && [ "$CALLS" -eq 4 ] && [ "$SLEEPS" = "5 10 20" ]; then
  pass "5xx then success on attempt 4: loaded, waits 5/10/20"
else
  fail "5xx recovery (code=$CODE calls=$CALLS sleeps='$SLEEPS')"; echo "$OUT"
fi

# 6d. slow attempts: the 240 s cap stops the loop before attempt 7
cp "$SB/bin/osc" "$SB/bin/osc_fast"
cat > "$SB/bin/osc" <<'EOF'
#!/bin/bash
n=$(cat "$SB/count" 2>/dev/null || echo 0)
echo $((n + 1)) > "$SB/count"
echo $(( $(cat "$SB/clock") + 60 )) > "$SB/clock"
echo "HTTP 503" >&2
exit 1
EOF
reset
run
expect_failed_state "slow attempts"
if [ "$CALLS" -eq 4 ] && [ "$SLEEPS" = "5 10 20" ]; then
  pass "slow attempts: cap stops the loop (4 attempts)"
else
  fail "slow cap (calls=$CALLS sleeps='$SLEEPS')"
fi
[ "$ELAPSED" -lt 300 ] && pass "slow attempts: failed signal below 300 s ($ELAPSED s)" || fail "slow attempts took $ELAPSED s"
cp "$SB/bin/osc_fast" "$SB/bin/osc"

# 7. success
reset; printf 'export FOO=bar\nexport BAZ=1\n' > "$SB/call1.out"
run
if [ "$CODE" -eq 0 ] && echo "$OUT" | grep -q 'Loaded 2 environment variable(s)' && echo "$OUT" | grep -q 'FOO=bar'; then
  pass "success: valid exports eval'ed and counted"
else
  fail "success path (code=$CODE)"; echo "$OUT"
fi

# 8. empty store: not a failure, no silent exit under set -e
reset
run
if [ "$CODE" -eq 0 ] && echo "$OUT" | grep -q "has no parameters" && echo "$OUT" | grep -q REACHED_DOCROOT; then
  pass "empty store: logs no-parameters line and continues"
else
  fail "empty store (code=$CODE)"; echo "$OUT"
fi

# 9. skip cases
reset
CONFIG_SVC="" run
if [ "$CODE" -eq 0 ] && [ "$CALLS" -eq 0 ] && echo "$OUT" | grep -q REACHED_DOCROOT; then
  pass "no CONFIG_SVC: block skipped"
else
  fail "no CONFIG_SVC (code=$CODE calls=$CALLS)"; echo "$OUT"
fi
reset
OSC_ACCESS_TOKEN="" run
if [ "$CODE" -eq 0 ] && [ "$CALLS" -eq 0 ] && echo "$OUT" | grep -q REACHED_DOCROOT; then
  pass "no OSC_ACCESS_TOKEN: block skipped"
else
  fail "no OSC_ACCESS_TOKEN (code=$CODE calls=$CALLS)"; echo "$OUT"
fi

# 11. secrets from stdout never reach the log (fake canary values only)
reset; echo "export DB_PASS='S3CR3T-canary'" > "$SB/call1.out"; echo 2 > "$SB/call1.exit"; echo boom > "$SB/call1.err"
for i in 2 3 4 5 6 7; do cp "$SB/call1.out" "$SB/call$i.out"; cp "$SB/call1.exit" "$SB/call$i.exit"; cp "$SB/call1.err" "$SB/call$i.err"; done
run
expect_failed_state "stdout leak, non-zero exit"
echo "$OUT" | grep -q 'exit code 2' && pass "non-zero exit: exit code printed" || fail "non-zero exit: exit code missing"
echo "$OUT" | grep -q 'S3CR3T-canary' && fail "non-zero exit: canary leaked" || pass "non-zero exit: canary absent from log"

reset; for i in 1 2 3 4 5 6 7; do echo "export MY-KEY='S3CR3T-canary'" > "$SB/call$i.out"; done
run
expect_failed_state "no valid export line"
echo "$OUT" | grep -q 'MY-KEY' && echo "$OUT" | grep -q 'values not logged' && pass "no valid export: key name and 'values not logged' shown" || fail "no valid export: diagnostic missing"
echo "$OUT" | grep -q 'S3CR3T-canary' && fail "no valid export: canary leaked" || pass "no valid export: canary absent from log"

reset; for i in 1 2 3 4 5 6 7; do echo 124 > "$SB/call$i.exit"; echo "export T_X='S3CR3T-canary'" > "$SB/call$i.out"; done
run
expect_failed_state "timeout with partial stdout"
echo "$OUT" | grep -q 'S3CR3T-canary' && fail "timeout: canary leaked" || pass "timeout: canary absent from log"

# 12. stderr is redacted: literal token, ghp_ token and JWT
JWT="eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.sig_abc-123"
GHP="ghp_abcdefghijklmnopqrstuvwxyz0123456789"
reset; echo 1 > "$SB/call1.exit"; echo "fail OSCTOKENLITERAL9 $GHP $JWT ECONNRESET" > "$SB/call1.err"
for i in 2 3 4 5 6 7; do cp "$SB/call1.exit" "$SB/call$i.exit"; cp "$SB/call1.err" "$SB/call$i.err"; done
OSC_ACCESS_TOKEN="OSCTOKENLITERAL9" run
expect_failed_state "stderr redaction"
if echo "$OUT" | grep -q '\[REDACTED\]' && ! echo "$OUT" | grep -q 'OSCTOKENLITERAL9' \
   && ! echo "$OUT" | grep -q "$GHP" && ! echo "$OUT" | grep -q "$JWT"; then
  pass "stderr: token, ghp_ and JWT redacted"
else
  fail "stderr redaction"; echo "$OUT"
fi

# 13. secret containing 'expired 401' on stdout does not change retry or hint
reset; for i in 1 2 3 4 5 6 7; do echo 1 > "$SB/call$i.exit"; echo "export X='expired 401'" > "$SB/call$i.out"; echo ECONNRESET > "$SB/call$i.err"; done
run
expect_failed_state "secret-dependent classifier"
[ "$CALLS" -eq 7 ] && pass "stdout content does not stop retries" || fail "classifier attempts=$CALLS"
echo "$OUT" | grep -q "update-my-app-config" && fail "stdout content triggered token hint" || pass "stdout content does not trigger token hint"

# 14. passing path: secret export still loaded, never logged
reset; printf "export FOO=bar\nexport SECRET_X='canary-ok'\n" > "$SB/call1.out"
run
if [ "$CODE" -eq 0 ] && echo "$OUT" | grep -q 'FOO=bar' && echo "$OUT" | grep -q 'Loaded 2 environment variable(s)' \
   && ! echo "$OUT" | grep -q 'canary-ok'; then
  pass "success: exports loaded, secret value not logged"
else
  fail "success with secret (code=$CODE)"; echo "$OUT"
fi

# 15. CLI killed by SIGTERM at the timeout: timeout reason, same attempts, failed state
reset; for i in 1 2 3 4 5 6 7; do echo 143 > "$SB/call$i.exit"; done
run
expect_failed_state "SIGTERM status 143"
[ "$CALLS" -eq 7 ] && pass "SIGTERM 143: 7 attempts" || fail "SIGTERM 143: attempts=$CALLS"
echo "$OUT" | grep -q 'timed out after 60s' && pass "SIGTERM 143: timeout reason" || fail "SIGTERM 143: reason missing"
reset; for i in 1 2 3 4 5 6 7; do echo 1 > "$SB/call$i.exit"; echo "npm error signal SIGTERM" > "$SB/call$i.err"; done
run
expect_failed_state "npm SIGTERM message"
[ "$CALLS" -eq 7 ] && pass "npm SIGTERM message: 7 attempts" || fail "npm SIGTERM message: attempts=$CALLS"
echo "$OUT" | grep -q 'timed out after 60s' && pass "npm SIGTERM message: timeout reason" || fail "npm SIGTERM message: reason missing"

# 10. entrypoint documents the set -e / command substitution trap
if grep -q 'set -e' "$ENTRYPOINT" && echo "$block" | grep -q 'x=\$(cmd)'; then
  pass "block documents the set -e / x=\$(cmd) pitfall"
else
  fail "set -e comment missing"
fi

rm -rf "$SB"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -gt 0 ] && exit 1
exit 0
