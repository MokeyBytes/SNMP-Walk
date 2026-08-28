#!/usr/bin/env bash
# Exercises mibs/fetch-mibs.sh, at its own CLI and filesystem seam, plus
# the seam this slice was built to demonstrate: the same numeric OID
# resolving to CISCO-STACKWISE-MIB::cswSwitchRole against the lab once
# the right modules are installed.
#
# No real network access is required for this test to pass. Everything
# except the final "resolves against the lab" section is checked against
# a throwaway local HTTP server serving synthetic fixture content (never
# real Cisco MIB text — see the license note in mibs/fetch-mibs.sh), or
# against addresses chosen to fail fast without ever leaving the host.
# The one section that needs the genuine Cisco content probes reachability
# first and prints a stated reason and skips, rather than failing, when
# it isn't there. See "resolves cswSwitchRole against the lab" below.
#
# Deliberately written without associative arrays or mapfile so it runs
# under bash 3.2 as well as bash 4+ (unlike tests/test_lab.sh, which
# needs 4+ for exactly those features).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FETCH_SH="$REPO_ROOT/mibs/fetch-mibs.sh"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="11161"
AGENT="${LAB_HOST}:${LAB_PORT}"
COMMUNITY="public"
CSW_SWITCH_ROLE_OID="1.3.6.1.4.1.9.9.500.1.2.1.1.3"

FAILURES=0

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_mibs.XXXXXX")"
FIXTURE_DIR="$WORK_DIR/fixture-server"
DEST_DIR="$WORK_DIR/dest"
HTTP_PID=""
LAB_STARTED_BY_THIS_TEST=0

# shellcheck disable=SC2329 # only reachable via the trap below
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" >/dev/null 2>&1 || true
        wait "$HTTP_PID" 2>/dev/null || true
    fi
    if [[ "$LAB_STARTED_BY_THIS_TEST" -eq 1 ]]; then
        "$LAB_SH" down >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

if [[ ! -x "$FETCH_SH" ]]; then
    fail "$FETCH_SH does not exist or is not executable"
    echo "test_mibs.sh: $FAILURES check(s) failed" >&2
    exit 1
fi

mkdir -p "$FIXTURE_DIR" "$DEST_DIR"

# --- A synthetic fixture server, never real Cisco content ------------------
# GOOD-TEST-MIB.my: shaped like a real MIB module (RFC 2578 ss3.2's own
# opening and closing forms), invented for this test.
cat >"$FIXTURE_DIR/GOOD-TEST-MIB.my" <<'EOF'
GOOD-TEST-MIB DEFINITIONS ::= BEGIN
-- A synthetic module invented for tests/test_mibs.sh. Not Cisco content.
IMPORTS
    OBJECT-TYPE FROM SNMPv2-SMI;
END
EOF

# ERROR-PAGE-MIB.my: served with HTTP 200 (unlike a real 404), but its
# body is not MIB source. Exercises the content check independently of
# the HTTP status check, since a CDN or proxy returning a "successful"
# error page for a rate limit or an outage is a real failure mode this
# script must still catch.
cat >"$FIXTURE_DIR/ERROR-PAGE-MIB.my" <<'EOF'
<html><body>rate limited, try again later</body></html>
EOF

# TRUNCATED-MIB.my: opens correctly but has no closing END line, as a
# connection cut off mid-transfer would look.
cat >"$FIXTURE_DIR/TRUNCATED-MIB.my" <<'EOF'
TRUNCATED-MIB DEFINITIONS ::= BEGIN
-- cut off mid-download, no closing END
EOF

# No file is created for MISSING-MIB.my; Python's http.server answers
# that request with a genuine 404, exercising the not-found path the
# same way Cisco's real repository does for an unknown module name.

# -u (unbuffered): stdout is redirected to a file below rather than a
# TTY, and Python fully buffers stdout in that case, so without -u the
# startup line this test polls for would not appear until the process
# buffer flushed or exited, well after this test gave up waiting for it.
python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$FIXTURE_DIR" \
    >"$WORK_DIR/httpd.log" 2>&1 &
HTTP_PID=$!

# Python's http.server prints the bound port to its own stderr/stdout on
# startup ("Serving HTTP on 127.0.0.1 port NNNNN"); poll the log rather
# than guessing a free port ourselves, which would race the OS for it.
FIXTURE_PORT=""
tries=40
while [[ "$tries" -gt 0 ]]; do
    FIXTURE_PORT="$(grep -oE 'port [0-9]+' "$WORK_DIR/httpd.log" 2>/dev/null | grep -oE '[0-9]+' | head -1)"
    if [[ -n "$FIXTURE_PORT" ]]; then
        break
    fi
    tries=$((tries - 1))
    sleep 0.1
done

if [[ -z "$FIXTURE_PORT" ]]; then
    fail "local fixture HTTP server never reported a port; see $WORK_DIR/httpd.log"
    echo "test_mibs.sh: $FAILURES check(s) failed" >&2
    exit 1
fi

FIXTURE_URL="http://127.0.0.1:${FIXTURE_PORT}"

echo "=== usage: no module name given fails with a usage message, not a crash ==="
NO_ARGS_OUTPUT="$("$FETCH_SH" 2>&1)"
NO_ARGS_STATUS=$?
if [[ "$NO_ARGS_STATUS" -eq 2 && "$NO_ARGS_OUTPUT" == *"usage:"* ]]; then
    pass "no-args invocation exits 2 with a usage message"
else
    fail "no-args invocation: expected exit 2 and a usage message, got exit $NO_ARGS_STATUS: $NO_ARGS_OUTPUT"
fi

echo "=== a well-formed module is fetched, verified, and installed ==="
GOOD_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" GOOD-TEST-MIB 2>&1)"
GOOD_STATUS=$?
if [[ "$GOOD_STATUS" -eq 0 && -f "$DEST_DIR/GOOD-TEST-MIB.my" ]]; then
    if grep -q "GOOD-TEST-MIB DEFINITIONS ::= BEGIN" "$DEST_DIR/GOOD-TEST-MIB.my"; then
        pass "GOOD-TEST-MIB.my fetched and installed with its real content"
    else
        fail "installed GOOD-TEST-MIB.my does not contain the fetched module's content"
    fi
else
    fail "fetching GOOD-TEST-MIB failed (exit $GOOD_STATUS): $GOOD_OUTPUT"
fi

echo "=== a missing module (HTTP 404) fails clearly and installs nothing ==="
MISSING_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" MISSING-MIB 2>&1)"
MISSING_STATUS=$?
if [[ "$MISSING_STATUS" -ne 0 && ! -e "$DEST_DIR/MISSING-MIB.my" ]]; then
    pass "a 404'd module fails (exit $MISSING_STATUS) and installs no file"
else
    fail "a 404'd module should fail and install nothing; got exit $MISSING_STATUS: $MISSING_OUTPUT"
fi
if [[ ! -e "$DEST_DIR/.MISSING-MIB.download" ]]; then
    pass "no leftover temp file after a failed fetch"
else
    fail "a temp download file was left behind after a failed fetch: $DEST_DIR/.MISSING-MIB.download"
fi

echo "=== an HTTP-200 error page is rejected as not-a-MIB, not installed as one ==="
ERRORPAGE_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" ERROR-PAGE-MIB 2>&1)"
ERRORPAGE_STATUS=$?
if [[ "$ERRORPAGE_STATUS" -ne 0 && ! -e "$DEST_DIR/ERROR-PAGE-MIB.my" ]]; then
    pass "a 200-status non-MIB body is rejected (exit $ERRORPAGE_STATUS) and not installed"
else
    fail "an HTTP-200 error page should be rejected as not-a-MIB; got exit $ERRORPAGE_STATUS: $ERRORPAGE_OUTPUT"
fi

echo "=== a body missing its closing END line is rejected as truncated ==="
TRUNC_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" TRUNCATED-MIB 2>&1)"
TRUNC_STATUS=$?
if [[ "$TRUNC_STATUS" -ne 0 && ! -e "$DEST_DIR/TRUNCATED-MIB.my" ]]; then
    pass "a body with no closing END is rejected (exit $TRUNC_STATUS) and not installed"
else
    fail "a truncated body should be rejected; got exit $TRUNC_STATUS: $TRUNC_OUTPUT"
fi

echo "=== re-running against an already-installed module leaves it alone (safe to re-run) ==="
# Mark the installed file so a real re-download would be detectable, then
# re-run without --force: the marker must survive.
echo "-- local marker: must survive an unforced re-run" >>"$DEST_DIR/GOOD-TEST-MIB.my"
CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" GOOD-TEST-MIB >/dev/null 2>&1
if grep -q "local marker: must survive" "$DEST_DIR/GOOD-TEST-MIB.my"; then
    pass "re-running without --force does not re-download an already-installed module"
else
    fail "re-running without --force overwrote an already-installed module"
fi

echo "=== --force does re-download and replaces the file ==="
CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" --force GOOD-TEST-MIB >/dev/null 2>&1
if ! grep -q "local marker: must survive" "$DEST_DIR/GOOD-TEST-MIB.my"; then
    pass "--force re-downloads and replaces an already-installed module"
else
    fail "--force did not re-download; the local marker is still present"
fi

echo "=== an unreachable server fails clearly, distinct from a 404 ==="
# Port 1 on localhost: a privileged port nothing binds to in this test,
# so the connection is refused immediately. No real network is touched.
UNREACHABLE_OUTPUT="$(CISCO_MIB_BASE_URL="http://127.0.0.1:1" "$FETCH_SH" -d "$DEST_DIR" GOOD-TEST-MIB --force 2>&1)"
UNREACHABLE_STATUS=$?
if [[ "$UNREACHABLE_STATUS" -ne 0 && "$UNREACHABLE_OUTPUT" == *"could not reach"* ]]; then
    pass "an unreachable server fails with a network-specific message, not a generic error"
else
    fail "expected a 'could not reach' message on connection failure; got exit $UNREACHABLE_STATUS: $UNREACHABLE_OUTPUT"
fi

echo "=== running two modules where one fails still fetches the other, and reports the failure ==="
CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" --force GOOD-TEST-MIB MISSING-MIB >"$WORK_DIR/mixed.log" 2>&1
MIXED_STATUS=$?
if [[ "$MIXED_STATUS" -ne 0 && -f "$DEST_DIR/GOOD-TEST-MIB.my" && ! -e "$DEST_DIR/MISSING-MIB.my" ]]; then
    pass "a mixed run installs the module that succeeded and reports overall failure"
else
    fail "a mixed run should install the good module and still report failure; exit $MIXED_STATUS, log: $(cat "$WORK_DIR/mixed.log")"
fi

echo "=== resolves cswSwitchRole against the lab (needs the real Cisco repository) ==="
# The only section of this test that needs the genuine content: net-snmp
# must actually compile Cisco's real CISCO-STACKWISE-MIB and its IMPORTS
# chain to resolve a name, and this repository vendors none of that
# content (decision 19), so it can only be exercised by fetching it for
# real. Probed first and skipped with a stated reason if unreachable,
# per this slice's brief, rather than failing a CI run with no network.
NETWORK_REASON=""
if ! command -v curl >/dev/null 2>&1; then
    NETWORK_REASON="curl is not on PATH"
elif ! command -v snmpwalk >/dev/null 2>&1 || ! command -v snmpget >/dev/null 2>&1; then
    NETWORK_REASON="net-snmp's snmpwalk/snmpget are not on PATH"
elif [[ ! -x "$LAB_SH" ]]; then
    NETWORK_REASON="$LAB_SH is missing or not executable"
else
    PROBE_CODE="$(curl -sS -o /dev/null --max-time 5 -w '%{http_code}' \
        "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/CISCO-SMI.my" 2>/dev/null)" || PROBE_CODE="000"
    if [[ "$PROBE_CODE" != "200" ]]; then
        NETWORK_REASON="raw.githubusercontent.com/cisco/cisco-mibs is not reachable right now (probe returned HTTP ${PROBE_CODE:-000})"
    fi
fi

if [[ -n "$NETWORK_REASON" ]]; then
    echo "SKIP: name-resolution-against-the-lab check skipped: $NETWORK_REASON"
else
    "$LAB_SH" down >/dev/null 2>&1 || true
    if "$LAB_SH" up >/dev/null 2>&1; then
        LAB_STARTED_BY_THIS_TEST=1

        BEFORE="$(snmpwalk -v2c -c "$COMMUNITY" -t 2 -r 2 "$AGENT" "$CSW_SWITCH_ROLE_OID" 2>&1)"
        if [[ "$BEFORE" == *"$CSW_SWITCH_ROLE_OID"* || "$BEFORE" == *"500.1.2.1.1.3"* ]] && [[ "$BEFORE" != *"cswSwitchRole"* ]]; then
            pass "before fetching MIBs, the walk prints the numeric OID, not cswSwitchRole: $BEFORE"
        else
            fail "expected an unresolved numeric walk before fetching MIBs; got: $BEFORE"
        fi

        LIVE_DEST_DIR="$WORK_DIR/live-mibs"
        LIVE_OUTPUT="$("$FETCH_SH" -d "$LIVE_DEST_DIR" CISCO-SMI CISCO-TC ENTITY-MIB CISCO-STACKWISE-MIB 2>&1)"
        LIVE_STATUS=$?
        if [[ "$LIVE_STATUS" -eq 0 ]]; then
            pass "fetch-mibs.sh installed the real dependency chain: $LIVE_OUTPUT"
        else
            fail "fetch-mibs.sh failed to install the real dependency chain (exit $LIVE_STATUS): $LIVE_OUTPUT"
        fi

        AFTER="$(MIBDIRS="+${LIVE_DEST_DIR}" MIBS="+CISCO-STACKWISE-MIB" \
            snmpwalk -v2c -c "$COMMUNITY" -t 2 -r 2 "$AGENT" "$CSW_SWITCH_ROLE_OID" 2>&1)"
        if [[ "$AFTER" == *"cswSwitchRole"* ]]; then
            pass "after fetching the MIBs, the same walk resolves by name: $AFTER"
        else
            fail "expected the walk to resolve to cswSwitchRole after fetching MIBs; got: $AFTER"
        fi

        "$LAB_SH" down >/dev/null 2>&1 || true
        LAB_STARTED_BY_THIS_TEST=0
    else
        fail "the lab did not start; cannot exercise the name-resolution seam"
    fi
fi

if [[ "$FAILURES" -eq 0 ]]; then
    echo "test_mibs.sh: all checks passed"
    exit 0
else
    echo "test_mibs.sh: $FAILURES check(s) failed"
    exit 1
fi
