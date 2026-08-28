#!/usr/bin/env bash
# Exercises use-cases/interfaces/: six recipes, each as a shell script and
# a Python script, at their own CLI seam against the offline lab.
#
# For every recipe this asserts three things, not two:
#   1. Its own output matches specific, known values from the lab's
#      fixture -- not merely "produced some rows" -- so a script that
#      quietly returns the wrong VLAN, the wrong ifIndex translation, or
#      the wrong error count is caught even though it still "succeeds".
#   2. The shell and Python versions produce byte-identical output for
#      the same request, which is this slice's own stated acceptance
#      criterion.
#   3. shellcheck is clean on every *.sh recipe and _lib.sh; ruff is
#      clean on every *.py recipe (this slice's declared seam, alongside
#      the lab).
#
# Requires lab/lab.sh up to already be running against LAB_HOST:LAB_PORT
# before this runs (mirrors tests/test_lib_bash.sh and
# tests/test_lib_python.py; several test files may need the lab running
# concurrently, so no test file here starts or stops it). Override with
# the LAB_HOST/LAB_PORT environment variables (decision 54), matching
# lab/lab.sh's own defaults when unset.
#
# The Python recipes default to SubprocessBackend, so this test's
# primary comparison needs only net-snmp on PATH. If pysnmp is
# importable by the python3 on PATH, this test also runs every recipe's
# Python side with --backend pysnmp and checks it against the shell
# output too; otherwise that section is skipped with a stated, counted
# reason (this repository installs nothing on the operator's machine to
# make that section run -- decision 50).
#
# Deliberately written without associative arrays or mapfile so it runs
# under bash 3.2 as well as bash 4+ (unlike tests/test_lab.sh, which
# needs 4+ for exactly those features).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
UC_DIR="$REPO_ROOT/use-cases/interfaces"
LAB_HOST="${LAB_HOST:-127.0.0.1}"
LAB_PORT="${LAB_PORT:-11161}"
AGENT="${LAB_HOST}:${LAB_PORT}"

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

skip() {
    echo "SKIP: $*"
    SKIPS=$((SKIPS + 1))
    if [[ -z "$SKIP_NAMES" ]]; then
        SKIP_NAMES="$*"
    else
        SKIP_NAMES="$SKIP_NAMES; $*"
    fi
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_use_cases_interfaces.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

CREDS="$WORK_DIR/creds.env"
cat > "$CREDS" <<'EOF'
SNMP_VERSION=2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$CREDS"

# ---------------------------------------------------------------------------
# 0. The lab must already be reachable, or nothing below means anything.
# ---------------------------------------------------------------------------

if ! command -v snmpget >/dev/null 2>&1; then
    fail "snmpget is not on PATH; cannot exercise any recipe"
    echo "test_use_cases_interfaces.sh: $FAILURES check(s) failed" >&2
    exit 1
fi

if ! snmpget -v2c -c public -t 2 -r 1 -Oqv "$AGENT" 1.3.6.1.2.1.1.1.0 >/dev/null 2>&1; then
    fail "the lab at $AGENT did not answer sysDescr.0; is lab/lab.sh up running? (LAB_HOST=$LAB_HOST LAB_PORT=$LAB_PORT)"
    echo "test_use_cases_interfaces.sh: $FAILURES check(s) failed" >&2
    exit 1
fi
pass "the lab at $AGENT is reachable"

# ---------------------------------------------------------------------------
# 1. shellcheck / ruff: this slice's own declared seam, alongside the lab.
# ---------------------------------------------------------------------------

echo "=== shellcheck is clean on every *.sh recipe and _lib.sh ==="
if command -v shellcheck >/dev/null 2>&1; then
    SC_TARGETS=("$UC_DIR"/*.sh)
    if shellcheck "${SC_TARGETS[@]}"; then
        pass "shellcheck clean on every shell file in use-cases/interfaces/"
    else
        fail "shellcheck reported findings against use-cases/interfaces/*.sh"
    fi
else
    skip "shellcheck check: shellcheck is not on PATH"
fi

echo "=== ruff is clean on every *.py recipe ==="
if command -v ruff >/dev/null 2>&1; then
    PY_TARGETS=("$UC_DIR"/*.py)
    if ruff check "${PY_TARGETS[@]}"; then
        pass "ruff clean on every Python file in use-cases/interfaces/"
    else
        fail "ruff reported findings against use-cases/interfaces/*.py"
    fi
else
    skip "ruff check: ruff is not on PATH"
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

PYSNMP_AVAILABLE=0
if command -v python3 >/dev/null 2>&1 && python3 -c "import pysnmp" >/dev/null 2>&1; then
    PYSNMP_AVAILABLE=1
fi

# run_pair NAME
#   Runs NAME.sh and NAME.py (subprocess backend) against the lab,
#   capturing stdout to $WORK_DIR/NAME.sh.out / $WORK_DIR/NAME.py.out.
#   Asserts both succeeded and produced byte-identical stdout. Also runs
#   NAME.py --backend pysnmp, into $WORK_DIR/NAME.pysnmp.out, when
#   pysnmp is available.
run_pair() {
    local name="$1" sh_out py_out pysnmp_out
    sh_out="$WORK_DIR/$name.sh.out"
    py_out="$WORK_DIR/$name.py.out"

    if "$UC_DIR/$name.sh" "$AGENT" "$CREDS" >"$sh_out" 2>"$WORK_DIR/$name.sh.err"; then
        pass "$name.sh ran against the lab"
    else
        fail "$name.sh exited non-zero against the lab: $(cat "$WORK_DIR/$name.sh.err")"
    fi

    if python3 "$UC_DIR/$name.py" "$AGENT" "$CREDS" >"$py_out" 2>"$WORK_DIR/$name.py.err"; then
        pass "$name.py (subprocess backend) ran against the lab"
    else
        fail "$name.py exited non-zero against the lab: $(cat "$WORK_DIR/$name.py.err")"
    fi

    if diff -u "$sh_out" "$py_out" >"$WORK_DIR/$name.diff" 2>&1; then
        pass "$name.sh and $name.py (subprocess backend) produce byte-identical output"
    else
        fail "$name.sh and $name.py disagree: $(cat "$WORK_DIR/$name.diff")"
    fi

    if [[ "$PYSNMP_AVAILABLE" -eq 1 ]]; then
        pysnmp_out="$WORK_DIR/$name.pysnmp.out"
        if python3 "$UC_DIR/$name.py" "$AGENT" "$CREDS" --backend pysnmp \
            >"$pysnmp_out" 2>"$WORK_DIR/$name.pysnmp.err"; then
            if diff -u "$sh_out" "$pysnmp_out" >"$WORK_DIR/$name.pysnmp.diff" 2>&1; then
                pass "$name.py --backend pysnmp agrees with $name.sh too"
            else
                fail "$name.py --backend pysnmp disagrees with $name.sh: $(cat "$WORK_DIR/$name.pysnmp.diff")"
            fi
        else
            fail "$name.py --backend pysnmp exited non-zero: $(cat "$WORK_DIR/$name.pysnmp.err")"
        fi
    fi
}

field() {
    # field FILE ROW_MATCH_COLUMN ROW_MATCH_VALUE WANT_COLUMN
    awk -F'\t' -v mc="$2" -v mv="$3" -v wc="$4" '$mc==mv{print $wc; found=1} END{if(!found) exit 1}' "$1"
}

row_count() {
    # row_count FILE: number of data rows, excluding the header line.
    awk 'END{print NR-1}' "$1"
}

if [[ "$PYSNMP_AVAILABLE" -eq 0 ]]; then
    skip "pysnmp-backend comparison: pysnmp is not importable by $(command -v python3 2>/dev/null || echo 'python3'); this repository installs nothing to fix that (decision 50)"
fi

# ---------------------------------------------------------------------------
# 2. Recipe 1: interface inventory
# ---------------------------------------------------------------------------

echo "=== 01-interface-inventory: 22 rows, known names/aliases/status ==="
run_pair "01-interface-inventory"
OUT="$WORK_DIR/01-interface-inventory.sh.out"
if [[ "$(row_count "$OUT")" -eq 22 ]]; then
    pass "01-interface-inventory: 22 rows"
else
    fail "01-interface-inventory: expected 22 rows, got $(row_count "$OUT")"
fi
if [[ "$(field "$OUT" 1 1 2)" == "GigabitEthernet1/0/1" ]]; then
    pass "01-interface-inventory: ifIndex 1 is GigabitEthernet1/0/1"
else
    fail "01-interface-inventory: ifIndex 1's ifDescr is wrong: $(field "$OUT" 1 1 2)"
fi
if [[ "$(field "$OUT" 1 8 4)" == "" && "$(field "$OUT" 1 8 5)" == "up/down" ]]; then
    pass "01-interface-inventory: ifIndex 8 has an empty alias and is up/down"
else
    fail "01-interface-inventory: ifIndex 8's alias/status is wrong: alias=[$(field "$OUT" 1 8 4)] status=[$(field "$OUT" 1 8 5)]"
fi
if [[ "$(field "$OUT" 1 16 5)" == "down/down" ]]; then
    pass "01-interface-inventory: ifIndex 16 (shutdown - spare) is down/down"
else
    fail "01-interface-inventory: ifIndex 16's status is wrong: $(field "$OUT" 1 16 5)"
fi

# ---------------------------------------------------------------------------
# 3. Recipe 2: error counters
# ---------------------------------------------------------------------------

echo "=== 02-error-counters: exactly the one erroring port, with its real counts ==="
run_pair "02-error-counters"
OUT="$WORK_DIR/02-error-counters.sh.out"
if [[ "$(row_count "$OUT")" -eq 1 ]]; then
    pass "02-error-counters: exactly one erroring port"
else
    fail "02-error-counters: expected 1 row, got $(row_count "$OUT")"
fi
if [[ "$(field "$OUT" 1 3 3)" == "47" && "$(field "$OUT" 1 3 7)" == "41" ]]; then
    pass "02-error-counters: ifIndex 3 shows ifInErrors=47 and dot3StatsFCSErrors=41"
else
    fail "02-error-counters: ifIndex 3's counters are wrong: ifInErrors=$(field "$OUT" 1 3 3) fcs=$(field "$OUT" 1 3 7)"
fi

# ---------------------------------------------------------------------------
# 4. Recipe 3: VLAN membership
# ---------------------------------------------------------------------------

echo "=== 03-vlan-membership: 16 access ports, Q-BRIDGE-MIB reported unsupported ==="
run_pair "03-vlan-membership"
OUT="$WORK_DIR/03-vlan-membership.sh.out"
if [[ "$(row_count "$OUT")" -eq 16 ]]; then
    pass "03-vlan-membership: 16 rows"
else
    fail "03-vlan-membership: expected 16 rows, got $(row_count "$OUT")"
fi
if [[ "$(field "$OUT" 1 1 3)" == "10" && "$(field "$OUT" 1 5 3)" == "20" ]]; then
    pass "03-vlan-membership: ifIndex 1 is VLAN 10, ifIndex 5 is VLAN 20"
else
    fail "03-vlan-membership: VLAN assignment is wrong: if1=$(field "$OUT" 1 1 3) if5=$(field "$OUT" 1 5 3)"
fi
if [[ "$(field "$OUT" 1 16 5)" == "shutdown" ]]; then
    pass "03-vlan-membership: ifIndex 16 is vmPortStatus shutdown"
else
    fail "03-vlan-membership: ifIndex 16's vmPortStatus is wrong: $(field "$OUT" 1 16 5)"
fi
if grep -q "Q-BRIDGE-MIB::dot1qVlanStaticName is unsupported" "$WORK_DIR/03-vlan-membership.sh.err"; then
    pass "03-vlan-membership.sh reports Q-BRIDGE-MIB unsupported on stderr"
else
    fail "03-vlan-membership.sh did not report Q-BRIDGE-MIB as unsupported"
fi
if grep -q "Q-BRIDGE-MIB::dot1qVlanStaticName is unsupported" "$WORK_DIR/03-vlan-membership.py.err"; then
    pass "03-vlan-membership.py reports Q-BRIDGE-MIB unsupported on stderr too"
else
    fail "03-vlan-membership.py did not report Q-BRIDGE-MIB as unsupported"
fi

# ---------------------------------------------------------------------------
# 5. Recipe 4: trunk configuration
# ---------------------------------------------------------------------------

echo "=== 04-trunk-configuration: 5 trunk ports, native VLAN 99, decoded VLAN bitmap ==="
run_pair "04-trunk-configuration"
OUT="$WORK_DIR/04-trunk-configuration.sh.out"
if [[ "$(row_count "$OUT")" -eq 5 ]]; then
    pass "04-trunk-configuration: 5 trunk ports"
else
    fail "04-trunk-configuration: expected 5 rows, got $(row_count "$OUT")"
fi
if [[ "$(field "$OUT" 1 17 4)" == "99" && "$(field "$OUT" 1 17 5)" == "MGMT-NATIVE" ]]; then
    pass "04-trunk-configuration: ifIndex 17's native VLAN is 99 (MGMT-NATIVE)"
else
    fail "04-trunk-configuration: ifIndex 17's native VLAN is wrong: $(field "$OUT" 1 17 4) $(field "$OUT" 1 17 5)"
fi
if [[ "$(field "$OUT" 1 17 6)" == "1,10,20,99" ]]; then
    pass "04-trunk-configuration: the 128-octet VlansEnabled bitmap decodes to 1,10,20,99"
else
    fail "04-trunk-configuration: the decoded VLAN list is wrong: $(field "$OUT" 1 17 6)"
fi
if [[ "$(field "$OUT" 1 21 2)" == "Port-channel1" ]]; then
    pass "04-trunk-configuration: ifIndex 21 (the port-channel) is present as a trunk"
else
    fail "04-trunk-configuration: ifIndex 21 is missing or wrong"
fi

# ---------------------------------------------------------------------------
# 6. Recipe 5: MAC address table
# ---------------------------------------------------------------------------

echo "=== 05-mac-address-table: bridge port -> ifIndex translation, decoded from the index ==="
run_pair "05-mac-address-table"
OUT="$WORK_DIR/05-mac-address-table.sh.out"
if [[ "$(row_count "$OUT")" -eq 5 ]]; then
    pass "05-mac-address-table: 5 FDB entries"
else
    fail "05-mac-address-table: expected 5 rows, got $(row_count "$OUT")"
fi
if [[ "$(field "$OUT" 1 aa:bb:cc:00:00:04 3)" == "17" ]]; then
    pass "05-mac-address-table: aa:bb:cc:00:00:04 (bridge port 117) translates to ifIndex 17"
else
    fail "05-mac-address-table: aa:bb:cc:00:00:04's ifIndex translation is wrong: $(field "$OUT" 1 aa:bb:cc:00:00:04 3)"
fi
if [[ "$(field "$OUT" 1 00:1a:6d:aa:bb:00 3)" == "unmapped" && "$(field "$OUT" 1 00:1a:6d:aa:bb:00 5)" == "self" ]]; then
    pass "05-mac-address-table: the switch's own MAC (bridge port 0, status self) reports ifIndex unmapped rather than a wrong guess"
else
    fail "05-mac-address-table: the self entry is wrong: ifIndex=$(field "$OUT" 1 00:1a:6d:aa:bb:00 3) status=$(field "$OUT" 1 00:1a:6d:aa:bb:00 5)"
fi

# ---------------------------------------------------------------------------
# 7. Recipe 6: neighbour discovery
# ---------------------------------------------------------------------------

echo "=== 06-neighbor-discovery: CDP and LLDP agree on the same two neighbours ==="
run_pair "06-neighbor-discovery"
OUT="$WORK_DIR/06-neighbor-discovery.sh.out"
if [[ "$(row_count "$OUT")" -eq 4 ]]; then
    pass "06-neighbor-discovery: 4 rows (2 CDP + 2 LLDP)"
else
    fail "06-neighbor-discovery: expected 4 rows, got $(row_count "$OUT")"
fi
CDP_17="$(awk -F'\t' '$1=="cdp" && $2==17{print $4}' "$OUT")"
LLDP_17="$(awk -F'\t' '$1=="lldp" && $2==17{print $4}' "$OUT")"
if [[ "$CDP_17" == "core-sw1.example.invalid" && "$LLDP_17" == "core-sw1.example.invalid" ]]; then
    pass "06-neighbor-discovery: CDP and LLDP, decoded through two independent index paths, agree that ifIndex 17's neighbour is core-sw1.example.invalid"
else
    fail "06-neighbor-discovery: CDP/LLDP disagree on ifIndex 17's neighbour: cdp=$CDP_17 lldp=$LLDP_17"
fi
CDP_19="$(awk -F'\t' '$1=="cdp" && $2==19{print $4}' "$OUT")"
LLDP_19="$(awk -F'\t' '$1=="lldp" && $2==19{print $4}' "$OUT")"
if [[ "$CDP_19" == "core-sw2.example.invalid" && "$LLDP_19" == "core-sw2.example.invalid" ]]; then
    pass "06-neighbor-discovery: CDP and LLDP also agree ifIndex 19's neighbour is core-sw2.example.invalid"
else
    fail "06-neighbor-discovery: CDP/LLDP disagree on ifIndex 19's neighbour: cdp=$CDP_19 lldp=$LLDP_19"
fi

# ---------------------------------------------------------------------------
# 8. Citation check: every OID used by this directory is cited.
# ---------------------------------------------------------------------------

echo "=== every OID in use-cases/interfaces/ is cited in reference/oids.csv ==="
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT" >"$WORK_DIR/citations.out" 2>&1; then
    pass "the citation checker passes with these recipes present: $(tail -1 "$WORK_DIR/citations.out")"
else
    fail "the citation checker failed: $(cat "$WORK_DIR/citations.out")"
fi

if [[ "$FAILURES" -eq 0 ]]; then
    echo "test_use_cases_interfaces.sh: all checks passed ($SKIPS skipped$([[ "$SKIPS" -gt 0 ]] && echo ": $SKIP_NAMES"))"
    exit 0
else
    echo "test_use_cases_interfaces.sh: $FAILURES check(s) failed ($SKIPS skipped$([[ "$SKIPS" -gt 0 ]] && echo ": $SKIP_NAMES"))"
    exit 1
fi
