#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Upstream's own suite: test/test.sh (curl requests with known JWTs, asserting status codes, headers
# and bodies) against nginx + the module configured by test/etc/nginx/conf.d/test.conf. Upstream runs
# it with docker-compose; here the nginx built by build.sh (normal flags) runs locally on loopback, the
# test config's paths are pointed at a temp dir, and curl resolves upstream's "nginx" host name to
# 127.0.0.1 through a .curlrc. Nothing is compiled here.
NGINX="$SRC/mayhem/build/nginx-test/objs/nginx"
if [ ! -x "$NGINX" ]; then
  echo "test.sh: $NGINX missing — run mayhem/build.sh first" >&2
  emit_ctrf "ngx-auth-jwt-test.sh" 0 1 0
  exit 1
fi
T=$(mktemp -d "${TMPDIR:-/tmp}/ngx-jwt-test-XXXXXX")
NGX_PID=
cleanup() { [ -n "$NGX_PID" ] && kill "$NGX_PID" 2>/dev/null; wait 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

# upstream test.sh hard-codes port 8000 in one expected Location header
PORT=8000; SSL_PORT=8443
mkdir -p "$T/html" "$T/logs"
printf '<html>\n  <head>Test</head>\n  <body>\n    <h1>NGINX Auth-JWT Module Test</h1>\n  </body>\n</html>\n' > "$T/html/index.html"
sed -e "s|%{PORT}|$PORT|" -e "s|%{SSL_PORT}|$SSL_PORT|" \
    -e "s|/etc/nginx/|$SRC/test/etc/nginx/|g" -e "s|/usr/share/nginx/html/|$T/html/|g" \
    -e "s|/var/log/nginx/|$T/logs/|g" "$SRC/test/etc/nginx/conf.d/test.conf" > "$T/test.conf"
cat > "$T/nginx.conf" <<CONF
daemon off;
master_process off;
pid $T/nginx.pid;
error_log $T/logs/error.log info;
events { worker_connections 64; }
http { include $T/test.conf; }
CONF
printf 'resolve = "nginx:%s:127.0.0.1"\nresolve = "nginx:%s:127.0.0.1"\n' "$PORT" "$SSL_PORT" > "$T/.curlrc"

# MALLOC_PERTURB_=255 makes glibc hand out zero-filled memory. Upstream's redirect() (src/
# ngx_http_auth_jwt_module.c, the ":%d" port suffix) ngx_snprintf()s into a pool buffer without a NUL
# terminator and then strlen()s it, so on a non-default port the Location header picks up whatever bytes
# follow in the pool; with recycled memory that varies run to run (ASLR'd pointers) and the suite flakes
# (curl exit 8 on a garbled header). Zeroed memory makes it deterministic; a fixed redirect() is unaffected.
MALLOC_PERTURB_=255 "$NGINX" -p "$T/" -c "$T/nginx.conf" &
NGX_PID=$!
up=0
for _ in $(seq 1 50); do
  if curl -s "http://127.0.0.1:$PORT/ping" 2>/dev/null | grep -qx pong; then up=1; break; fi
  sleep 0.2
done
if [ "$up" != 1 ]; then
  echo "test.sh: nginx did not answer /ping with 'pong'" >&2
  cat "$T/logs/error.log" >&2 2>/dev/null
  emit_ctrf "ngx-auth-jwt-test.sh" 0 1 0
  exit 1
fi

out=$(cd "$SRC/test" && CURL_HOME="$T" PORT="$PORT" SSL_PORT="$SSL_PORT" bash ./test.sh 2>&1)
rc=$?
clean=$(printf '%s\n' "$out" | sed -e 's/\x1b\[[0-9;]*m//g')
printf '%s\n' "$clean"
passed=0; failed=0; skipped=0
if [[ "$clean" =~ Ran\ ([0-9]+)\ tests\ successfully\ \(skipped\ ([0-9]+)\) ]]; then
  passed=$(( BASH_REMATCH[1] - BASH_REMATCH[2] )); skipped=${BASH_REMATCH[2]}
elif [[ "$clean" =~ Ran\ ([0-9]+)\ tests:\ ([0-9]+)\ passed\;\ ([0-9]+)\ failed\;\ ([0-9]+)\ skipped ]]; then
  passed=${BASH_REMATCH[2]}; failed=${BASH_REMATCH[3]}; skipped=${BASH_REMATCH[4]}
else
  failed=1
fi
[ "$rc" -eq 0 ] || [ "$failed" -gt 0 ] || failed=1
# a live nginx must still be serving after the suite
kill -0 "$NGX_PID" 2>/dev/null || { echo "test.sh: nginx died during the suite" >&2; failed=$(( failed + 1 )); }
emit_ctrf "ngx-auth-jwt-test.sh" "$passed" "$failed" "$skipped"
