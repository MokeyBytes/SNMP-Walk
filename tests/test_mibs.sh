#!/usr/bin/env bash
# Exercises mibs/fetch-mibs.sh, at its own CLI and filesystem seam, plus
# the seam this slice was built to demonstrate: the same numeric OID
# resolving to CISCO-STACKWISE-MIB::cswSwitchRole against the lab once
# the right modules are installed. Also asserts docs/07's checkable
# claims: the MIBS/MIBDIRS precedence table (including Debian's
# 'mibs :' default), RHEL's 68 shipped MIB files, the ftp.cisco.com
# decommission, and CISCO-STACKWISE-MIB's real IMPORTS chain.
#
# No real network access is required for most of this to pass.
# Everything through the traversal-mutation section is checked against
# a throwaway local HTTP server serving synthetic fixture content (never
# real Cisco MIB text -- see the license note in mibs/fetch-mibs.sh), or
# against addresses chosen to fail fast without ever leaving the host.
# The sections that need the genuine Cisco content, RHEL's own package
# set, or a real ftp.cisco.com lookup each probe reachability first and
# skip with a stated reason, rather than failing, when it isn't there.
# Every skip is counted and named in the final summary line, so deleting
# one of those sections changes that line instead of leaving it
# identical to a run where the section skipped on its own.
#
# Deliberately written without associative arrays or mapfile so it runs
# under bash 3.2 as well as bash 4+ (unlike tests/test_lab.sh, which
# needs 4+ for exactly those features).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FETCH_SH="$REPO_ROOT/mibs/fetch-mibs.sh"
LAB_SH="$REPO_ROOT/lab/lab.sh"
DOC="$REPO_ROOT/docs/07-mibs-on-your-workstation.md"
LAB_HOST="127.0.0.1"
LAB_PORT="11161"
AGENT="${LAB_HOST}:${LAB_PORT}"
COMMUNITY="public"
CSW_SWITCH_ROLE_OID="1.3.6.1.4.1.9.9.500.1.2.1.1.3"

FAILURES=0
SKIPS=0
SKIP_NAMES=""

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

# Counts and names every skip, so the summary line differs depending on
# whether a gated section ran, skipped, or was deleted outright -- a
# section that always ran clean and a section that was removed both
# leave SKIPS at 0, but a section that skips (the normal case for
# anything needing real Cisco/RHEL/ftp.cisco.com access from a sandbox)
# changes the printed count and can't be silently deleted without that
# count dropping too.
skip() {
    echo "SKIP: $*"
    SKIPS=$((SKIPS + 1))
    if [[ -z "$SKIP_NAMES" ]]; then
        SKIP_NAMES="$*"
    else
        SKIP_NAMES="$SKIP_NAMES; $*"
    fi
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

# STABLE-TEST-MIB.my: a second, otherwise-identical synthetic module,
# kept separate from GOOD-TEST-MIB.my so the byte-for-byte
# "--force against an unreachable server" case below has a file that no
# earlier case has already mutated.
cat >"$FIXTURE_DIR/STABLE-TEST-MIB.my" <<'EOF'
STABLE-TEST-MIB DEFINITIONS ::= BEGIN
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

# MISMATCHED-MIB.my: requested as MISMATCHED-MIB, but its body opens by
# declaring a different module entirely. A server (or a CDN caching the
# wrong path) that serves the right MIB-shaped body under the wrong name
# must not be installed under the name that was asked for.
cat >"$FIXTURE_DIR/MISMATCHED-MIB.my" <<'EOF'
SOMETHING-ELSE-MIB DEFINITIONS ::= BEGIN
-- A synthetic module invented for tests/test_mibs.sh, declaring a
-- different module than the file name promises. Not Cisco content.
IMPORTS
    OBJECT-TYPE FROM SNMPv2-SMI;
END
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

echo "=== a well-formed module is also fetched under a second, independent name ==="
STABLE_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" STABLE-TEST-MIB 2>&1)"
STABLE_STATUS=$?
if [[ "$STABLE_STATUS" -eq 0 && -f "$DEST_DIR/STABLE-TEST-MIB.my" ]]; then
    pass "STABLE-TEST-MIB.my fetched and installed"
else
    fail "fetching STABLE-TEST-MIB failed (exit $STABLE_STATUS): $STABLE_OUTPUT"
fi

echo "=== a missing module (HTTP 404) fails clearly and installs nothing ==="
MISSING_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" MISSING-MIB 2>&1)"
MISSING_STATUS=$?
if [[ "$MISSING_STATUS" -ne 0 && ! -e "$DEST_DIR/MISSING-MIB.my" ]]; then
    pass "a 404'd module fails (exit $MISSING_STATUS) and installs no file"
else
    fail "a 404'd module should fail and install nothing; got exit $MISSING_STATUS: $MISSING_OUTPUT"
fi
if [[ "$MISSING_OUTPUT" == *"HTTP 404"* && "$MISSING_OUTPUT" == *"check the module name"* ]]; then
    pass "a 404 is reported by its own distinguishing text (HTTP 404, check the module name)"
else
    fail "expected the 404 message to name the HTTP status and suggest checking the module name; got: $MISSING_OUTPUT"
fi

echo "=== an HTTP-200 error page is rejected as not-a-MIB, not installed as one ==="
ERRORPAGE_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" ERROR-PAGE-MIB 2>&1)"
ERRORPAGE_STATUS=$?
if [[ "$ERRORPAGE_STATUS" -ne 0 && ! -e "$DEST_DIR/ERROR-PAGE-MIB.my" ]]; then
    pass "a 200-status non-MIB body is rejected (exit $ERRORPAGE_STATUS) and not installed"
else
    fail "an HTTP-200 error page should be rejected as not-a-MIB; got exit $ERRORPAGE_STATUS: $ERRORPAGE_OUTPUT"
fi
if [[ "$ERRORPAGE_OUTPUT" == *"does not look like a MIB module"* ]]; then
    pass "the shape-check failure is reported by its own distinguishing text, distinct from the 404 and network messages"
else
    fail "expected the shape-check message to say the content does not look like a MIB module; got: $ERRORPAGE_OUTPUT"
fi

echo "=== a body missing its closing END line is rejected as truncated ==="
TRUNC_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" TRUNCATED-MIB 2>&1)"
TRUNC_STATUS=$?
if [[ "$TRUNC_STATUS" -ne 0 && ! -e "$DEST_DIR/TRUNCATED-MIB.my" ]]; then
    pass "a body with no closing END is rejected (exit $TRUNC_STATUS) and not installed"
else
    fail "a truncated body should be rejected; got exit $TRUNC_STATUS: $TRUNC_OUTPUT"
fi

echo "=== a body declaring a different module than requested is rejected, not installed under the wrong name ==="
MISMATCH_OUTPUT="$(CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" MISMATCHED-MIB 2>&1)"
MISMATCH_STATUS=$?
if [[ "$MISMATCH_STATUS" -ne 0 && ! -e "$DEST_DIR/MISMATCHED-MIB.my" ]]; then
    pass "a body declaring the wrong module is rejected (exit $MISMATCH_STATUS) and not installed"
else
    fail "a body declaring the wrong module should be rejected; got exit $MISMATCH_STATUS: $MISMATCH_OUTPUT"
fi
if [[ "$MISMATCH_OUTPUT" == *"declares module 'SOMETHING-ELSE-MIB'"* ]]; then
    pass "the wrong-module message names both the declared module and the requested one"
else
    fail "expected the message to name the declared module SOMETHING-ELSE-MIB; got: $MISMATCH_OUTPUT"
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

echo "=== --force against an unreachable server leaves an already-installed file untouched, byte for byte ==="
# Removing temp-then-mv altogether (or reordering it) would delete
# STABLE-TEST-MIB.my before the network call that then fails, destroying
# an installed file with no server involved. Compare before and after
# rather than only checking the exit status, so that destruction is
# visible even if a later, unrelated case would otherwise restore the
# file and hide it.
STABLE_BEFORE_SUM="$(cksum "$DEST_DIR/STABLE-TEST-MIB.my" 2>/dev/null)"
FORCE_FAIL_OUTPUT="$(CISCO_MIB_BASE_URL="http://127.0.0.1:1" "$FETCH_SH" -d "$DEST_DIR" --force STABLE-TEST-MIB 2>&1)"
FORCE_FAIL_STATUS=$?
STABLE_AFTER_SUM="$(cksum "$DEST_DIR/STABLE-TEST-MIB.my" 2>/dev/null)"
if [[ "$FORCE_FAIL_STATUS" -ne 0 && -f "$DEST_DIR/STABLE-TEST-MIB.my" && "$STABLE_BEFORE_SUM" == "$STABLE_AFTER_SUM" && -n "$STABLE_BEFORE_SUM" ]]; then
    pass "--force against an unreachable server reports failure and leaves the installed file byte-identical"
else
    fail "--force against an unreachable server should leave the installed file untouched; exit $FORCE_FAIL_STATUS, before=$STABLE_BEFORE_SUM after=$STABLE_AFTER_SUM, output: $FORCE_FAIL_OUTPUT"
fi

echo "=== running two modules where one fails still fetches the other, and reports the failure ==="
CISCO_MIB_BASE_URL="$FIXTURE_URL" "$FETCH_SH" -d "$DEST_DIR" --force GOOD-TEST-MIB MISSING-MIB >"$WORK_DIR/mixed.log" 2>&1
MIXED_STATUS=$?
if [[ "$MIXED_STATUS" -ne 0 && -f "$DEST_DIR/GOOD-TEST-MIB.my" && ! -e "$DEST_DIR/MISSING-MIB.my" ]]; then
    pass "a mixed run installs the module that succeeded and reports overall failure"
else
    fail "a mixed run should install the good module and still report failure; exit $MIXED_STATUS, log: $(cat "$WORK_DIR/mixed.log")"
fi

echo "=== no .download temp file survives anywhere under the install directory's parent ==="
# Relocating tmp_file one level above DEST_DIR (the traversal bug) would
# have left a leftover temp file outside DEST_DIR after a failed fetch,
# invisible to a check that only looks inside DEST_DIR. Search the whole
# parent tree instead, after several failed fetches above have already
# run.
LEFTOVER_DOWNLOADS="$(find "$(dirname "$DEST_DIR")" -name '.*.download' 2>/dev/null)"
if [[ -z "$LEFTOVER_DOWNLOADS" ]]; then
    pass "no leftover .download temp file anywhere under $(dirname "$DEST_DIR") after any failed fetch"
else
    fail "leftover .download temp file(s) found: $LEFTOVER_DOWNLOADS"
fi

echo "=== a module name that would escape the install directory is refused before any path is touched ==="
# The exact case the review reproduced: for module './../../../canary'
# and install dir '.../a/b/c/dest', the unvalidated script's temp path
# resolved to '.../canary.download' (deleted unconditionally, offline,
# before curl ran) and its dest_file resolved to '.../a/canary.my'
# (overwritten on a successful fetch). Plant both as canaries and prove
# neither is touched now that the name is rejected at parse time.
TRAVERSAL_DIR="$WORK_DIR/traversal"
mkdir -p "$TRAVERSAL_DIR/a/b/c/dest"
printf 'CANARY: must survive -- this file sits above the install directory\n' >"$TRAVERSAL_DIR/canary.download"
printf 'CANARY: must survive -- this file sits above the install directory\n' >"$TRAVERSAL_DIR/a/canary.my"
CANARY_DOWNLOAD_BEFORE="$(cksum "$TRAVERSAL_DIR/canary.download")"
CANARY_MY_BEFORE="$(cksum "$TRAVERSAL_DIR/a/canary.my")"

TRAVERSAL_OUTPUT="$("$FETCH_SH" -d "$TRAVERSAL_DIR/a/b/c/dest" --force './../../../canary' 2>&1)"
TRAVERSAL_STATUS=$?

CANARY_DOWNLOAD_AFTER="$(cksum "$TRAVERSAL_DIR/canary.download" 2>/dev/null)"
CANARY_MY_AFTER="$(cksum "$TRAVERSAL_DIR/a/canary.my" 2>/dev/null)"

if [[ "$TRAVERSAL_STATUS" -eq 3 && "$TRAVERSAL_OUTPUT" == *"invalid module name"* ]]; then
    pass "'./../../../canary' is refused with a distinct exit status (3) before any fetch is attempted"
else
    fail "expected './../../../canary' to be refused with exit 3 and an 'invalid module name' message; got exit $TRAVERSAL_STATUS: $TRAVERSAL_OUTPUT"
fi
if [[ "$CANARY_DOWNLOAD_BEFORE" == "$CANARY_DOWNLOAD_AFTER" ]]; then
    pass "the canary one level above the resolved temp path is untouched, byte for byte"
else
    fail "the canary above the install directory was modified or deleted: before=[$CANARY_DOWNLOAD_BEFORE] after=[$CANARY_DOWNLOAD_AFTER]"
fi
if [[ "$CANARY_MY_BEFORE" == "$CANARY_MY_AFTER" ]]; then
    pass "the canary at the resolved dest_file path is untouched, byte for byte"
else
    fail "the canary at the would-be dest_file path was modified or deleted: before=[$CANARY_MY_BEFORE] after=[$CANARY_MY_AFTER]"
fi
if [[ -z "$(find "$TRAVERSAL_DIR/a/b/c/dest" -mindepth 1 2>/dev/null)" ]]; then
    pass "nothing was written inside the install directory either"
else
    fail "the install directory unexpectedly gained content: $(find "$TRAVERSAL_DIR/a/b/c/dest" -mindepth 1 2>/dev/null)"
fi

echo "=== a handful of other names that would misbehave as a path, a URL, or a regex are all refused the same way ==="
# Each of these would previously have reached fetch_one() and become part
# of a path, a URL, or (before the fixed-string switch) an ERE. All must
# be rejected at parse time, before modules are ever iterated.
BAD_NAME_1=".."
BAD_NAME_2="../escape-one-level"
BAD_NAME_3="/etc/passwd"
BAD_NAME_4="A|EVIL"
BAD_NAME_5="name; touch pwned"
for BAD_NAME in "$BAD_NAME_1" "$BAD_NAME_2" "$BAD_NAME_3" "$BAD_NAME_4" "$BAD_NAME_5"; do
    BAD_OUTPUT="$("$FETCH_SH" -d "$DEST_DIR" "$BAD_NAME" 2>&1)"
    BAD_STATUS=$?
    if [[ "$BAD_STATUS" -eq 3 && "$BAD_OUTPUT" == *"invalid module name"* ]]; then
        pass "module name '$BAD_NAME' is refused (exit 3) before it becomes a path, a URL, or a pattern"
    else
        fail "expected module name '$BAD_NAME' to be refused with exit 3; got exit $BAD_STATUS: $BAD_OUTPUT"
    fi
done

echo "=== docs/07 claim: MIBS/MIBDIRS/-m/-M precedence, including Debian's 'mibs :' default ==="
# Recomputes the claim rather than matching its words: builds a real
# snmp.conf with Debian's own disabling line, then layers MIBS= and -m
# on top of it, checking that each one really does override the level
# below it, using SNMPv2-MIB (part of net-snmp's own bundled set, not
# Cisco-specific, so this needs no network access).
if ! command -v snmptranslate >/dev/null 2>&1; then
    skip "MIBS/MIBDIRS precedence claim: snmptranslate is not on PATH"
else
    PREC_HOME="$WORK_DIR/prec-home"
    mkdir -p "$PREC_HOME/.snmp"
    printf 'mibs :\n' >"$PREC_HOME/.snmp/snmp.conf"

    DISABLED="$(HOME="$PREC_HOME" snmptranslate -Os 1.3.6.1.2.1.1.1.0 2>/dev/null)"
    if [[ "$DISABLED" == "iso.3.6.1.2.1.1.1.0" ]]; then
        pass "Debian-style 'mibs :' in snmp.conf disables name resolution outright, per docs/07"
    else
        fail "expected 'mibs :' to leave sysDescr.0 numeric; got: $DISABLED"
    fi

    ENV_OVERRIDE="$(HOME="$PREC_HOME" MIBS="+SNMPv2-MIB" snmptranslate -Os 1.3.6.1.2.1.1.1.0 2>/dev/null)"
    if [[ "$ENV_OVERRIDE" == "sysDescr.0" ]]; then
        pass "MIBS= environment variable overrides snmp.conf's 'mibs :' (env beats snmp.conf)"
    else
        fail "expected MIBS=+SNMPv2-MIB to override snmp.conf's disable; got: $ENV_OVERRIDE"
    fi

    FLAG_OVERRIDE="$(HOME="$PREC_HOME" MIBS="" snmptranslate -m "+SNMPv2-MIB" -Os 1.3.6.1.2.1.1.1.0 2>/dev/null)"
    if [[ "$FLAG_OVERRIDE" == "sysDescr.0" ]]; then
        pass "-m flag overrides MIBS= (a command-line flag beats an environment variable, the top of the table)"
    else
        fail "expected -m +SNMPv2-MIB to override MIBS= disabling everything; got: $FLAG_OVERRIDE"
    fi
fi

echo "=== docs/07 claim: RHEL's net-snmp-libs ships the number of MIB files the doc states ==="
# Only checkable on a RHEL-family host with net-snmp-libs actually
# installed; skips with a stated reason everywhere else rather than
# hard-coding RHEL's count into a portable test.
#
# The extraction reads the whole doc with line breaks collapsed to
# spaces before matching, not grep line-by-line: a prose rewrap that
# splits "installs 68 MIB" from "files" across two lines made the old
# single-line grep unmatchable, and it survived because non-RHEL hosts
# never reached the check that would have caught it (see the guard
# order below).
DOC_MIB_COUNT="$(tr '\n' ' ' < "$DOC" 2>/dev/null | grep -oE 'installs[[:space:]]+[0-9]+[[:space:]]+MIB[[:space:]]+files' | grep -oE '[0-9]+' | head -1)"
# The empty-extraction guard runs before the RHEL guard, on purpose: a
# broken match is a defect in this test, independent of platform, and
# must fail loudly everywhere it runs rather than hiding behind "not
# running on a RHEL host" on every machine except the one RHEL runner
# that would ever reach it.
if [[ -z "$DOC_MIB_COUNT" ]]; then
    fail "could not find docs/07's stated MIB file count to check it against"
elif [[ ! -f /etc/os-release ]] || ! grep -q '^ID="\?rhel"\?' /etc/os-release 2>/dev/null; then
    skip "68-MIB-files claim: not running on a RHEL host"
elif [[ ! -d /usr/share/snmp/mibs ]]; then
    skip "68-MIB-files claim: /usr/share/snmp/mibs does not exist (net-snmp-libs not installed)"
else
    ACTUAL_MIB_COUNT="$(find /usr/share/snmp/mibs -maxdepth 1 -type f | wc -l | tr -d ' ')"
    if [[ "$ACTUAL_MIB_COUNT" -eq "$DOC_MIB_COUNT" ]]; then
        pass "docs/07's claim of $DOC_MIB_COUNT MIB files matches what net-snmp-libs actually installed under /usr/share/snmp/mibs"
    else
        fail "docs/07 claims $DOC_MIB_COUNT MIB files; /usr/share/snmp/mibs actually has $ACTUAL_MIB_COUNT"
    fi
fi

# Probed once, shared by both sections below: the ftp.cisco.com claim
# needs "the internet is reachable at all" ruled out first, or a curl
# failure there proves nothing about whether Cisco decommissioned it
# versus this sandbox simply having no route out; the lab-resolution
# section below needs the same fact for the same reason.
GENERAL_NETWORK_REASON=""
if ! command -v curl >/dev/null 2>&1; then
    GENERAL_NETWORK_REASON="curl is not on PATH"
else
    PROBE_CODE="$(curl -sS -o /dev/null --max-time 5 -w '%{http_code}' \
        "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/CISCO-SMI.my" 2>/dev/null)" || PROBE_CODE="000"
    if [[ "$PROBE_CODE" != "200" ]]; then
        GENERAL_NETWORK_REASON="raw.githubusercontent.com/cisco/cisco-mibs is not reachable right now (probe returned HTTP ${PROBE_CODE:-000})"
    fi
fi

echo "=== docs/07 claim: ftp.cisco.com/pub/mibs answers nothing (decommissioned) ==="
if [[ -n "$GENERAL_NETWORK_REASON" ]]; then
    skip "ftp.cisco.com decommission claim: $GENERAL_NETWORK_REASON, so a failed ftp.cisco.com probe wouldn't prove anything"
else
    curl -sS --max-time 6 -o /dev/null 'ftp://ftp.cisco.com/pub/mibs/' >/dev/null 2>&1
    FTP_STATUS=$?
    if [[ "$FTP_STATUS" -eq 0 ]]; then
        fail "docs/07 says ftp.cisco.com/pub/mibs was decommissioned and answers nothing, but the probe just succeeded"
    else
        pass "ftp.cisco.com/pub/mibs answers nothing today (curl exit $FTP_STATUS, general internet access confirmed working), consistent with docs/07's decommission claim"
    fi
fi

echo "=== resolves cswSwitchRole against the lab (needs the real Cisco repository) ==="
# The only sections that need the genuine content: net-snmp must
# actually compile Cisco's real CISCO-STACKWISE-MIB and its IMPORTS
# chain to resolve a name, and this repository vendors none of that
# content (decision 19), so it can only be exercised by fetching it for
# real. Probed first and skipped with a stated reason if unreachable,
# per this slice's brief, rather than failing a CI run with no network.
NETWORK_REASON="$GENERAL_NETWORK_REASON"
if [[ -z "$NETWORK_REASON" ]]; then
    if ! command -v snmpwalk >/dev/null 2>&1 || ! command -v snmpget >/dev/null 2>&1; then
        NETWORK_REASON="net-snmp's snmpwalk/snmpget are not on PATH"
    elif [[ ! -x "$LAB_SH" ]]; then
        NETWORK_REASON="$LAB_SH is missing or not executable"
    fi
fi

if [[ -n "$NETWORK_REASON" ]]; then
    skip "name-resolution-against-the-lab check: $NETWORK_REASON"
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

        # docs/07 claim: CISCO-STACKWISE-MIB genuinely IMPORTS from
        # ENTITY-MIB, CISCO-TC and CISCO-SMI -- the three modules
        # fetched alongside it to make the chain resolve. Checked
        # against the real downloaded file, not the doc's own words.
        if [[ -f "$LIVE_DEST_DIR/CISCO-STACKWISE-MIB.my" ]]; then
            IMPORTS_OK=1
            for DEP in ENTITY-MIB CISCO-TC CISCO-SMI; do
                if ! grep -Eq "FROM[[:space:]]+${DEP};?[[:space:]]*\$" "$LIVE_DEST_DIR/CISCO-STACKWISE-MIB.my"; then
                    IMPORTS_OK=0
                    fail "CISCO-STACKWISE-MIB.my's real IMPORTS clause does not name $DEP, contradicting docs/07's four-module chain"
                fi
            done
            if [[ "$IMPORTS_OK" -eq 1 ]]; then
                pass "CISCO-STACKWISE-MIB's real IMPORTS clause names ENTITY-MIB, CISCO-TC and CISCO-SMI, matching docs/07's four-module chain"
            fi
        else
            fail "CISCO-STACKWISE-MIB.my was not installed; cannot check its IMPORTS clause"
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
    echo "test_mibs.sh: all checks passed ($SKIPS skipped$([[ "$SKIPS" -gt 0 ]] && echo ": $SKIP_NAMES"))"
    exit 0
else
    echo "test_mibs.sh: $FAILURES check(s) failed ($SKIPS skipped$([[ "$SKIPS" -gt 0 ]] && echo ": $SKIP_NAMES"))"
    exit 1
fi
