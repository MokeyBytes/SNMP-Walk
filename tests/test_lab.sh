#!/usr/bin/env bash
# Exercises the offline lab as a real client against a real agent: starts
# it, walks it with net-snmp, and stops it again. This is the slice 2 seam
# eight later slices are verified against, so this test is deliberately
# not a mock of any of it.
#
# Requires net-snmp's snmpwalk/snmpbulkwalk and python3 on PATH. Cleans up
# the lab on any exit path, including a failed assertion.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="11161"
COMMUNITY="public"

FAILURES=0

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

# shellcheck disable=SC2329 # only reachable via the trap below
cleanup() {
    "$LAB_SH" down >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== starting from a cold stop, in case a previous run left the lab up ==="
"$LAB_SH" down >/dev/null 2>&1 || true

echo "=== lab up ==="
if ! "$LAB_SH" up; then
    fail "lab/lab.sh up did not succeed"
    exit 1
fi

echo "=== snmpwalk returns the simulated Catalyst 9300 stack sysDescr ==="
SYSDESCR="$(snmpwalk -v2c -c "$COMMUNITY" -t 2 -r 2 -Oqv \
    "${LAB_HOST}:${LAB_PORT}" 1.3.6.1.2.1.1.1.0 2>&1)"
if [[ "$SYSDESCR" == *"Catalyst 9300"* ]]; then
    pass "sysDescr names the Catalyst 9300 stack: $SYSDESCR"
else
    fail "sysDescr did not mention Catalyst 9300; got: $SYSDESCR"
fi

echo "=== snmpbulkwalk of ifTable returns more than one row ==="
IF_ROWS="$(snmpbulkwalk -v2c -c "$COMMUNITY" -t 2 -r 2 -On \
    "${LAB_HOST}:${LAB_PORT}" 1.3.6.1.2.1.2.2.1.2 2>/dev/null | wc -l | tr -d ' ')"
if [[ "$IF_ROWS" -gt 1 ]]; then
    pass "ifTable bulk walk returned $IF_ROWS rows"
else
    fail "ifTable bulk walk returned $IF_ROWS row(s), expected more than one"
fi

echo "=== every OID in the fixture is cited ==="
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT"; then
    pass "citation check passed"
else
    fail "citation check failed"
fi

echo "=== lab down ==="
if ! "$LAB_SH" down; then
    fail "lab/lab.sh down did not succeed"
fi

if [[ "$FAILURES" -eq 0 ]]; then
    echo "test_lab.sh: all checks passed"
    exit 0
else
    echo "test_lab.sh: $FAILURES check(s) failed"
    exit 1
fi
