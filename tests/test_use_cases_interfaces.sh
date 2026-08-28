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
# -1. use-cases/README.md's secret-exposure claim must state the same
#     ordering docs/05 and use-cases/interfaces/README.md do (decision 90):
#     the secret is captured at execve, before net-snmp's own argv scrub
#     runs, so nothing about "never" or "before a ps can catch it" belongs
#     here. Not lab-dependent; a document check.
# ---------------------------------------------------------------------------

echo "=== use-cases/README.md's secret-exposure claim matches docs/05's ordering, not a stronger one ==="
UC_ROOT_README="$REPO_ROOT/use-cases/README.md"
uc_root_readme_normalized="$(tr '\n' ' ' <"$UC_ROOT_README" | tr -s ' ')"
if printf '%s' "$uc_root_readme_normalized" | grep -qF "before a \`ps\` can catch it"; then
    fail "use-cases/README.md still claims the scrub beats ps to it, an ordering guarantee net-snmp does not give (docs/05 says the opposite: captured at execve, before the scrub)"
elif printf '%s' "$uc_root_readme_normalized" | grep -qF "never in a process listing"; then
    fail "use-cases/README.md still says the secret is 'never' in a process listing, dropping docs/05's hedge"
else
    pass "use-cases/README.md does not overstate the process-listing ordering"
fi
if printf '%s' "$uc_root_readme_normalized" | grep -qF "shows nothing there" && \
   printf '%s' "$uc_root_readme_normalized" | grep -qF "execve auditing"; then
    pass "use-cases/README.md states the mechanism the way use-cases/interfaces/README.md and docs/05 do"
else
    fail "use-cases/README.md is missing the corrected mechanism wording ('shows nothing there' / 'execve auditing')"
fi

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

    if "$UC_DIR/$name.sh" "$CREDS" "$AGENT" >"$sh_out" 2>"$WORK_DIR/$name.sh.err"; then
        pass "$name.sh ran against the lab"
    else
        fail "$name.sh exited non-zero against the lab: $(cat "$WORK_DIR/$name.sh.err")"
    fi

    if python3 "$UC_DIR/$name.py" "$CREDS" "$AGENT" >"$py_out" 2>"$WORK_DIR/$name.py.err"; then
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
        if python3 "$UC_DIR/$name.py" "$CREDS" "$AGENT" --backend pysnmp \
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

# start_side_agent NAME CONTENT
#   Starts a second, throwaway offline agent -- this repository's own
#   lab responder (decision 50: never installed twice), never the main
#   lab at $AGENT -- serving CONTENT as community "public" on a port
#   derived from LAB_PORT, so a concurrent suite run against a
#   different LAB_PORT does not collide. Used only to prove a recipe's
#   behaviour on data the main fixture cannot represent (a MIB genuinely
#   absent, an instance genuinely missing) without editing that fixture
#   or reference/oids.csv. On success, prints "PID PORT" to stdout. On
#   failure -- the lab's own venv was never provisioned in this
#   worktree (lab/lab.sh up has not run), or the chosen port never
#   answered -- prints nothing and returns 1, so the caller skips
#   rather than fails.
SNMPSIM_BIN="$REPO_ROOT/lab/.venv/bin/snmpsim-command-responder"

start_side_agent() {
    local name="$1" content="$2" dir serve port pid tries=20
    if [[ ! -x "$SNMPSIM_BIN" ]]; then
        return 1
    fi
    dir="$WORK_DIR/side-agent-$name"
    serve="$dir/serve"
    mkdir -p "$serve"
    printf '%s\n' "$content" >"$serve/public.snmprec"
    port=$((LAB_PORT + 100 + (RANDOM % 400)))
    "$SNMPSIM_BIN" "--data-dir=$serve" "--cache-dir=$dir/cache" \
        "--agent-udpv4-endpoint=127.0.0.1:${port}" \
        >"$dir/lab.log" 2>&1 &
    pid=$!
    while (( tries > 0 )); do
        if snmpget -v2c -c public -t 1 -r 0 -Oqv "127.0.0.1:${port}" 1.3.6.1.2.1.1.1.0 >/dev/null 2>&1; then
            printf '%s %s\n' "$pid" "$port"
            return 0
        fi
        tries=$((tries - 1))
        sleep 0.25
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 1
}

stop_side_agent() {
    local pid="$1"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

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

echo "=== 02-error-counters: the decision-16 probe genuinely gates the FCS column ==="
# The main lab's fixture has EtherLike-MIB fully populated, so a
# mutant that skips snmp_probe_mib and walks dot3StatsFCSErrors
# unconditionally produces the same output there. A second agent with
# no EtherLike-MIB data at all is the only way to observe the probe
# actually deciding anything.
NOETHER_CONTENT='1.3.6.1.2.1.1.1.0|4|no-etherlike test agent
1.3.6.1.2.1.2.2.1.2.3|4|GigabitEthernet1/0/3
1.3.6.1.2.1.2.2.1.13.3|65|0
1.3.6.1.2.1.2.2.1.14.3|65|47
1.3.6.1.2.1.2.2.1.19.3|65|0
1.3.6.1.2.1.2.2.1.20.3|65|0
1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999|4x|00aabbccddee'
SIDE="$(start_side_agent noetherlike "$NOETHER_CONTENT")"
if [[ -n "$SIDE" ]]; then
    SIDE_PID="${SIDE% *}"
    SIDE_PORT="${SIDE#* }"
    NOETHER_OUT="$WORK_DIR/02-error-counters.noetherlike.out"
    NOETHER_ERR="$WORK_DIR/02-error-counters.noetherlike.err"
    "$UC_DIR/02-error-counters.sh" "$CREDS" "127.0.0.1:${SIDE_PORT}" \
        >"$NOETHER_OUT" 2>"$NOETHER_ERR"
    if grep -q "EtherLike-MIB::dot3StatsFCSErrors is unsupported" "$NOETHER_ERR"; then
        pass "02-error-counters.sh reports EtherLike-MIB unsupported, not silence, against an agent with no EtherLike-MIB data at all"
    else
        fail "02-error-counters.sh did not report EtherLike-MIB unsupported against a no-EtherLike-MIB agent: $(cat "$NOETHER_ERR")"
    fi
    if [[ "$(field "$NOETHER_OUT" 1 3 7 2>/dev/null)" == "unsupported" ]]; then
        pass "02-error-counters.sh: the FCS column prints 'unsupported', not a fabricated count, when EtherLike-MIB is genuinely absent"
    else
        fail "02-error-counters.sh: the FCS column against a no-EtherLike-MIB agent is wrong: $(field "$NOETHER_OUT" 1 3 7 2>/dev/null)"
    fi
    stop_side_agent "$SIDE_PID"
else
    skip "decision-16 probe check for 02-error-counters: could not start a second, minimal offline agent ($SNMPSIM_BIN missing, or its port never answered)"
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
if [[ "$(field "$OUT" 1 1 4)" == "static" ]]; then
    pass "03-vlan-membership: ifIndex 1's vmVlanType resolves to the label 'static', not a bare integer"
else
    fail "03-vlan-membership: ifIndex 1's vmVlanType is wrong: $(field "$OUT" 1 1 4)"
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
if [[ "$(field "$OUT" 1 17 3)" == "trunking" ]]; then
    pass "04-trunk-configuration: ifIndex 17's trunkStatus resolves to the label 'trunking', not a bare integer"
else
    fail "04-trunk-configuration: ifIndex 17's trunkStatus is wrong: $(field "$OUT" 1 17 3)"
fi
if grep -q "FETCH-FAILED" "$WORK_DIR/04-trunk-configuration.sh.err" 2>/dev/null; then
    fail "04-trunk-configuration.sh reported FETCH-FAILED against the healthy lab; the 128-octet bitmap fetch should not fail here"
else
    pass "04-trunk-configuration.sh: every vlansEnabled fetch against the healthy lab succeeded (no FETCH-FAILED)"
fi

echo "=== 04-trunk-configuration: a truncated or missing vlansEnabled bitmap reports FETCH-FAILED, not a blank allowed-VLAN list ==="
# The main lab's fixture answers every trunk port's 128-octet bitmap
# in full, so a mutant that only reads the first 16 octets still
# decodes VLANs 1,10,20,99 correctly there (every set bit in the
# fixture lives in bytes 0, 1, 2 and 12, all inside the first 16). A
# second agent that has the trunk's other columns but genuinely lacks
# the vlansEnabled instance is the only way to observe the fetch fail.
NOVLANS_CONTENT='1.3.6.1.2.1.1.1.0|4|no-vlansenabled test agent
1.3.6.1.2.1.2.2.1.2.17|4|TenGigabitEthernet1/1/1
1.3.6.1.4.1.9.9.46.1.6.1.1.5.17|2|99
1.3.6.1.4.1.9.9.46.1.6.1.1.14.17|2|1'
SIDE="$(start_side_agent novlansenabled "$NOVLANS_CONTENT")"
if [[ -n "$SIDE" ]]; then
    SIDE_PID="${SIDE% *}"
    SIDE_PORT="${SIDE#* }"
    NOVLANS_OUT="$WORK_DIR/04-trunk-configuration.novlans.out"
    NOVLANS_ERR="$WORK_DIR/04-trunk-configuration.novlans.err"
    "$UC_DIR/04-trunk-configuration.sh" "$CREDS" "127.0.0.1:${SIDE_PORT}" \
        >"$NOVLANS_OUT" 2>"$NOVLANS_ERR"
    if [[ "$(field "$NOVLANS_OUT" 1 17 6 2>/dev/null)" == "FETCH-FAILED" ]]; then
        pass "04-trunk-configuration.sh prints FETCH-FAILED, not a blank list, when vlanTrunkPortVlansEnabled is genuinely missing"
    else
        fail "04-trunk-configuration.sh printed a blank/wrong allowed-VLAN list instead of FETCH-FAILED: $(field "$NOVLANS_OUT" 1 17 6 2>/dev/null)"
    fi
    if grep -q "trunk-configuration: fetching" "$NOVLANS_ERR"; then
        pass "04-trunk-configuration.sh diagnoses the failed bitmap fetch on stderr"
    else
        fail "04-trunk-configuration.sh gave no stderr diagnosis for the failed bitmap fetch"
    fi
    stop_side_agent "$SIDE_PID"
else
    skip "vlansEnabled fetch-failure check for 04-trunk-configuration: could not start a second, minimal offline agent ($SNMPSIM_BIN missing, or its port never answered)"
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

echo "=== 06-neighbor-discovery: CDP and LLDP agree on two neighbours, and a third is CDP-only ==="
run_pair "06-neighbor-discovery"
OUT="$WORK_DIR/06-neighbor-discovery.sh.out"
# Decision 76: Te1/1/2 (ifIndex 18) carries a CDP neighbour with no
# LLDP counterpart, so this fixture's CDP branch is genuinely reachable
# instead of always agreeing with LLDP by coincidence. That makes the
# right row count 5 (3 CDP + 2 LLDP), not the 4 a purely-agreeing
# fixture would produce -- and asserting the count alone can't tell
# "CDP found a real extra neighbour" apart from "CDP or LLDP duplicated
# a row" or "CDP fired on a port that also has LLDP", so every case
# below is checked by protocol and by ifIndex, not by count alone.
CDP_COUNT="$(awk -F'\t' '$1=="cdp"' "$OUT" | wc -l | tr -d ' ')"
LLDP_COUNT="$(awk -F'\t' '$1=="lldp"' "$OUT" | wc -l | tr -d ' ')"
if [[ "$CDP_COUNT" -eq 3 && "$LLDP_COUNT" -eq 2 ]]; then
    pass "06-neighbor-discovery: 3 CDP rows and 2 LLDP rows (5 total)"
else
    fail "06-neighbor-discovery: expected 3 CDP + 2 LLDP rows, got $CDP_COUNT CDP + $LLDP_COUNT LLDP"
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
CDP_18="$(awk -F'\t' '$1=="cdp" && $2==18{print $4}' "$OUT")"
LLDP_18="$(awk -F'\t' '$1=="lldp" && $2==18{print $4}' "$OUT")"
if [[ "$CDP_18" == "legacy-agg1.example.invalid" ]]; then
    pass "06-neighbor-discovery: ifIndex 18's CDP-only neighbour legacy-agg1.example.invalid is present, attributed to cdp"
else
    fail "06-neighbor-discovery: ifIndex 18's CDP neighbour is wrong or missing: cdp=$CDP_18"
fi
if [[ -z "$LLDP_18" ]]; then
    pass "06-neighbor-discovery: ifIndex 18 has no LLDP row -- the CDP branch genuinely found something LLDP did not"
else
    fail "06-neighbor-discovery: ifIndex 18 unexpectedly has an LLDP neighbour too: lldp=$LLDP_18"
fi

echo "=== 06-neighbor-discovery: lldpLocPortDesc, a source neither CDP nor the BRIDGE-MIB translation touches, names the same interfaces ==="
# lldpLocPortDesc is cited (reference/oids.csv) and present in the
# fixture but unused by any recipe. It is indexed by lldpLocPortNum
# (the local bridge port number) directly, and LLDP-MIB's own
# DESCRIPTION says it "equals ifDescr when the agent supports RFC
# 2863" -- so it names an interface without going through
# dot1dBasePortIfIndex at all, a genuinely separate route from both the
# CDP path (which never translates) and the LLDP path this directory's
# own recipe uses (which does).
LLDP_DESC_117="$(snmpget -v2c -c public -t 2 -r 2 -Oqv "$AGENT" 1.0.8802.1.1.2.1.3.7.1.4.117 2>/dev/null | tr -d '"')"
if [[ "$LLDP_DESC_117" == "TenGigabitEthernet1/1/1" ]]; then
    pass "lldpLocPortDesc.117 names TenGigabitEthernet1/1/1, matching ifIndex 17's ifDescr from IF-MIB"
else
    fail "lldpLocPortDesc.117 is wrong or missing: got '$LLDP_DESC_117'"
fi
LLDP_DESC_119="$(snmpget -v2c -c public -t 2 -r 2 -Oqv "$AGENT" 1.0.8802.1.1.2.1.3.7.1.4.119 2>/dev/null | tr -d '"')"
if [[ "$LLDP_DESC_119" == "TenGigabitEthernet2/1/1" ]]; then
    pass "lldpLocPortDesc.119 names TenGigabitEthernet2/1/1, matching ifIndex 19's ifDescr from IF-MIB"
else
    fail "lldpLocPortDesc.119 is wrong or missing: got '$LLDP_DESC_119'"
fi

# ---------------------------------------------------------------------------
# 8. decision 59: a walk stays inside its own subtree.
# ---------------------------------------------------------------------------
#
# None of the six recipes above walks a column that reaches the very
# end of the agent's whole tree, so none of them can show the
# strict-descendant guard in _lib.sh's uc_walk_column doing anything --
# deleting it leaves this suite green. Exercising uc_walk_column
# directly, at its own seam, against two subtrees the six recipes never
# touch closes that gap: a subtree cited in reference/oids.csv but
# wholly unpopulated by this fixture (Q-BRIDGE-MIB's
# dot1qVlanStaticName; see recipe 3), and the lexicographically last
# populated column in the whole fixture (CISCO-STACKWISE-MIB's
# cswSwitchMacAddress), which runs a walk off the true end of the
# agent's tree, where net-snmp fabricates a trailing row repeating the
# last real OID beside its own end-of-view text.

echo "=== decision 59: uc_walk_column stays inside its own subtree, including at the very end of the agent's tree ==="
(
    set -uo pipefail
    # This subshell would otherwise inherit the outer script's own
    # `trap ... EXIT` (which removes the whole $WORK_DIR) and compose
    # onto it: lib/snmp_common.sh chains its credentials-cleanup trap
    # onto whatever EXIT trap is already set (decision 66), so without
    # clearing it here, this subshell's own exit would delete
    # $WORK_DIR itself, taking every file this test still needs with it.
    trap - EXIT
    # shellcheck source=/dev/null
    . "$REPO_ROOT/lib/snmp_common.sh"
    # shellcheck source=/dev/null
    . "$UC_DIR/_lib.sh"
    snmp_load_credentials "$CREDS" || exit 1
    snmp_build_args || exit 1

    empty_count="$(uc_walk_column "1.3.6.1.2.1.17.7.1.4.3.1.1" | wc -l | tr -d ' ')"
    printf 'EMPTY=%s\n' "$empty_count"

    last_count="$(uc_walk_column "1.3.6.1.4.1.9.9.500.1.2.1.1.7" | wc -l | tr -d ' ')"
    printf 'LAST=%s\n' "$last_count"
) >"$WORK_DIR/decision59.out" 2>"$WORK_DIR/decision59.err"

if [[ "$(grep -o 'EMPTY=[0-9]*' "$WORK_DIR/decision59.out")" == "EMPTY=0" ]]; then
    pass "uc_walk_column of an entirely unpopulated but cited subtree (Q-BRIDGE-MIB::dot1qVlanStaticName) returns 0 rows"
else
    fail "uc_walk_column of an unpopulated subtree did not return 0 rows: $(cat "$WORK_DIR/decision59.out") $(cat "$WORK_DIR/decision59.err")"
fi
if [[ "$(grep -o 'LAST=[0-9]*' "$WORK_DIR/decision59.out")" == "LAST=2" ]]; then
    pass "uc_walk_column of the lexicographically last populated column (cswSwitchMacAddress) returns exactly its 2 real rows, not a 3rd fabricated end-of-view row"
else
    fail "uc_walk_column of the last populated column returned the wrong row count: $(cat "$WORK_DIR/decision59.out") $(cat "$WORK_DIR/decision59.err")"
fi

# ---------------------------------------------------------------------------
# 9. decision 66: no recipe leaves its credentials directory behind.
# ---------------------------------------------------------------------------

echo "=== decision 66: no recipe leaves its credentials directory behind on a clean exit (TMPDIR redirected) ==="
for recipe_sh in "$UC_DIR"/0[1-6]-*.sh; do
    recipe_name="$(basename "$recipe_sh" .sh)"
    CRED_TMPDIR="$WORK_DIR/decision66-$recipe_name"
    mkdir -p "$CRED_TMPDIR"
    if TMPDIR="$CRED_TMPDIR" "$recipe_sh" "$CREDS" "$AGENT" \
        >"$WORK_DIR/decision66-$recipe_name.out" 2>"$WORK_DIR/decision66-$recipe_name.err"; then
        LEFTOVER="$(find "$CRED_TMPDIR" -mindepth 1 2>/dev/null)"
        if [[ -z "$LEFTOVER" ]]; then
            pass "$recipe_name.sh leaves nothing in TMPDIR after a clean exit (no snmp.conf, no credentials directory)"
        else
            fail "$recipe_name.sh left files behind in TMPDIR after exit: $LEFTOVER"
        fi
    else
        fail "$recipe_name.sh did not exit cleanly for the decision-66 credentials-cleanup check: $(cat "$WORK_DIR/decision66-$recipe_name.err")"
    fi
done

# ---------------------------------------------------------------------------
# 10. Citation check: every OID used by this directory is cited.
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
