#!/usr/bin/env bash
# tests/test-entrypoint-osaas-cli-pin.sh
#
# The @osaas/cli version is pinned once per Dockerfile (ENV OSAAS_CLI_VERSION),
# the CLI is installed into the image from that variable at build time, and
# scripts/docker-entrypoint.sh runs the installed binary: no npx, no registry
# access at container start.

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# Test 1: no unpinned @osaas/cli@latest reference remains
if grep -rn '@osaas/cli@latest' scripts Dockerfile* >/dev/null; then
  fail "an unpinned @osaas/cli@latest reference remains"
else
  pass "no @osaas/cli@latest reference in scripts or Dockerfile"
fi

# Test 2: no npx call and no @latest in the entrypoint or any Dockerfile
if grep -n 'npx\|@latest' "$ENTRYPOINT" Dockerfile* | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -q .; then
  fail "npx or @latest still referenced in entrypoint/Dockerfile"
else
  pass "no npx and no @latest in entrypoint/Dockerfile"
fi

# Tests 3-4: each Dockerfile pins an exact version once and installs from it
for df in Dockerfile*; do
  if [ "$(grep -cE '^ENV OSAAS_CLI_VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$df")" -eq 1 ]; then
    pass "$df pins OSAAS_CLI_VERSION to an exact version once"
  else
    fail "$df does not pin OSAAS_CLI_VERSION exactly once"
  fi
  if grep -q 'npm install --global.*"@osaas/cli@${OSAAS_CLI_VERSION}"' "$df"; then
    pass "$df installs the CLI from \${OSAAS_CLI_VERSION}"
  else
    fail "$df does not install the CLI from \${OSAAS_CLI_VERSION}"
  fi
done

# Test 5: the entrypoint calls the installed binary by absolute path
if grep -q '/usr/local/bin/osc web config-to-env' "$ENTRYPOINT"; then
  pass "entrypoint runs /usr/local/bin/osc"
else
  fail "entrypoint does not run /usr/local/bin/osc"
fi

# Test 6: the install RUN removes the npm cache in the same layer; a cached
# tarball under /root/.npm/_cacache fails the maker secret scan
for df in Dockerfile*; do
  run=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$df" | grep '^RUN .*npm install --global')
  if echo "$run" | grep -q 'npm cache clean --force' && echo "$run" | grep -q 'rm -rf /root/\.npm'; then
    pass "$df install RUN removes the npm cache"
  else
    fail "$df install RUN does not remove the npm cache"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [ $FAIL -gt 0 ]; then
  exit 1
fi
exit 0
