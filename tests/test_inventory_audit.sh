#!/usr/bin/env bash
# Exercises scripts/inventory-audit.sh and scripts/inventory-audit.py against
# the offline lab (docs/11-inventory-audit.md).
#
# What this proves, and how each check would go red if the thing it
# protects were broken (decisions 41, 43 — this file's own mutation run is
# recorded in this slice's build report, not repeated here as code):
#
#   - the containment tree is really reconstructed from
#     entPhysicalContainedIn, not assumed flat or fixed-depth: checked by
#     asserting specific parent/child indentation relationships and that
#     the tree has exactly one root (decision 46's single-rooted promise).
#     Flattening the tree, or hardcoding a depth, breaks these.
#   - the stack-role mapping (master->active, standby stays standby) is
#     really applied, not just echoing CISCO-STACKWISE-MIB's own raw
#     enum text: checked against both stack members' known roles.
#   - the sensor arithmetic (value x 10^scale x 10^-precision) is really
#     computed, not hardcoded: this test recomputes every one of the ten
#     transceiver sensor readings independently, with awk floating-point
#     division, from the *raw* entSensorType/Scale/Precision/Value walked
#     live from the lab, and compares against what each script printed.
#     Corrupting the formula in either script disagrees with this
#     independently-computed expectation and goes red.
#   - the bash and Python implementations produce byte-identical output
#     against the same agent: diffed directly.
#   - "probe, never assume" (decision 16): cefcFanTrayOperStatus is
#     genuinely unpopulated on this agent even though its sibling table,
#     cefcFRUPowerOperStatus, is populated; both scripts must report the
#     fan rows "unsupported", never blank, never invented.
#
# Requires bash 4+ (associative arrays), same guard as tests/test_lab.sh
# and tests/test_lib_bash.sh (decision 48).

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "test_inventory_audit.sh requires bash 4 or newer (associative arrays)." >&2
    echo "This shell is ${BASH_VERSION:-not bash}." >&2
    exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INVENTORY_SH="$REPO_ROOT/scripts/inventory-audit.sh"
INVENTORY_PY="$REPO_ROOT/scripts/inventory-audit.py"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="${LAB_PORT:-11161}"
AGENT="${LAB_HOST}:${LAB_PORT}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_inventory_audit.XXXXXX")"
LAB_STARTED=0

# shellcheck disable=SC2329 # invoked indirectly, via the trap just below
cleanup() {
    if [[ "$LAB_STARTED" -eq 1 ]]; then
        LAB_PORT="$LAB_PORT" "$LAB_SH" down >/dev/null 2>&1 || true
    fi
    rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

summary() {
    echo
    echo "test_inventory_audit.sh: $PASS passed, $FAIL failed"
    [[ "$FAIL" -eq 0 ]]
}

# ---------------------------------------------------------------------------
# 0. Both scripts must exist and be runnable at all (red at base).
# ---------------------------------------------------------------------------
if [[ -x "$INVENTORY_SH" ]]; then
    pass "scripts/inventory-audit.sh exists and is executable"
else
    fail "scripts/inventory-audit.sh does not exist (or is not executable) at $INVENTORY_SH"
fi
if [[ -f "$INVENTORY_PY" ]]; then
    pass "scripts/inventory-audit.py exists"
else
    fail "scripts/inventory-audit.py does not exist at $INVENTORY_PY"
fi
if [[ "$FAIL" -gt 0 ]]; then
    echo "Nothing else can run without both scripts; stopping here." >&2
    summary
    exit $?
fi

# ---------------------------------------------------------------------------
# Setup: a locked-down v2c credentials file, and the lab.
# ---------------------------------------------------------------------------
CREDS="$WORK_DIR/creds.env"
cat > "$CREDS" <<'EOF'
SNMP_VERSION=2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$CREDS"

echo "Starting the lab on $AGENT ..."
if LAB_PORT="$LAB_PORT" "$LAB_SH" up >/dev/null 2>&1; then
    LAB_STARTED=1
    pass "lab/lab.sh up succeeded"
else
    fail "lab/lab.sh up did not succeed"
    summary
    exit $?
fi

# ---------------------------------------------------------------------------
# 1. Run the bash implementation.
# ---------------------------------------------------------------------------
BASH_OUT="$WORK_DIR/bash.out"
BASH_ERR="$WORK_DIR/bash.err"
if "$INVENTORY_SH" "$CREDS" "$LAB_HOST" "$LAB_PORT" >"$BASH_OUT" 2>"$BASH_ERR"; then
    pass "inventory-audit.sh ran against the lab and exited 0"
else
    fail "inventory-audit.sh exited non-zero against the lab: $(cat "$BASH_ERR")"
fi

# ---------------------------------------------------------------------------
# 2. Run the Python implementation, gated on pysnmp the same way
#    tests/test_lib_python.py already gates its own pysnmp-backed cases
#    (decision 34): loud and non-zero on a fresh clone, never a silent skip.
# ---------------------------------------------------------------------------
PY_OUT="$WORK_DIR/py.out"
PY_ERR="$WORK_DIR/py.err"
PYSNMP_AVAILABLE=0
if "$PYTHON_BIN" -c "import pysnmp" >/dev/null 2>&1; then
    PYSNMP_AVAILABLE=1
fi

if [[ "$PYSNMP_AVAILABLE" -eq 1 ]]; then
    if "$PYTHON_BIN" "$INVENTORY_PY" "$CREDS" "$LAB_HOST" "$LAB_PORT" >"$PY_OUT" 2>"$PY_ERR"; then
        pass "inventory-audit.py ran against the lab and exited 0"
    else
        fail "inventory-audit.py exited non-zero against the lab: $(cat "$PY_ERR")"
    fi
else
    echo "UNVERIFIED — pysnmp is not installed under $PYTHON_BIN (pip install -r requirements.txt):" >&2
    echo "  the byte-identical, tree, role-mapping and sensor-arithmetic checks below will not run." >&2
    if [[ "${SNMPAUDIT_ALLOW_UNVERIFIED:-}" != "1" ]]; then
        echo "Set SNMPAUDIT_ALLOW_UNVERIFIED=1 to run anyway (same message, exit status reflects only what ran)." >&2
        fail "pysnmp not available under $PYTHON_BIN and SNMPAUDIT_ALLOW_UNVERIFIED is not set to 1"
        summary
        exit $?
    fi
fi

if [[ "$PYSNMP_AVAILABLE" -eq 0 ]]; then
    summary
    exit $?
fi

# ---------------------------------------------------------------------------
# 3. Byte-identical output between the two implementations.
# ---------------------------------------------------------------------------
if diff -u "$BASH_OUT" "$PY_OUT" >"$WORK_DIR/diff.txt"; then
    pass "inventory-audit.sh and inventory-audit.py produce byte-identical output"
else
    fail "bash and python output differ:
$(cat "$WORK_DIR/diff.txt")"
fi

# ---------------------------------------------------------------------------
# 4. The containment tree is really reconstructed, not assumed flat.
#    Single root (decision 46), and specific parent/child indentation.
# ---------------------------------------------------------------------------
root_lines="$(grep -c '^1 stack ' "$BASH_OUT" || true)"
if [[ "$root_lines" -eq 1 ]]; then
    pass "exactly one root entity (entPhysicalIndex 1, class stack) in the tree"
else
    fail "expected exactly one root line matching '^1 stack ', found $root_lines"
fi

# entity 1000 (chassis) is a direct child of 1 (stack): one two-space
# indent level. entity 1001 (module) is a child of 1000: two levels.
# entity 1101 (port) is a child of 1001: three levels. entity 11091 (SFP
# module) is a child of 1109 (port): four levels. entity 110911 (sensor)
# is a child of 11091: five levels. A flattened tree, or one that assumes
# a fixed depth, cannot reproduce this exact nesting.
declare -A EXPECT_INDENT=(
    [1000]=1 [1001]=2 [1101]=3 [1109]=3 [11091]=4 [110911]=5
    [2000]=1 [2001]=2 [2101]=3 [2109]=3 [21091]=4 [210911]=5
)
for idx in "${!EXPECT_INDENT[@]}"; do
    want_indent="${EXPECT_INDENT[$idx]}"
    line="$(grep -E "^( ){0,10}${idx} " "$BASH_OUT" | head -1)"
    if [[ -z "$line" ]]; then
        fail "no tree line found for entPhysicalIndex $idx"
        continue
    fi
    stripped="${line#"${line%%[! ]*}"}"
    spaces=$(( ${#line} - ${#stripped} ))
    got_indent=$(( spaces / 2 ))
    if [[ "$got_indent" -eq "$want_indent" ]]; then
        pass "entPhysicalIndex $idx is nested at depth $want_indent (parent chain via entPhysicalContainedIn)"
    else
        fail "entPhysicalIndex $idx: expected nesting depth $want_indent, got $got_indent (line: '$line')"
    fi
done

# ---------------------------------------------------------------------------
# 5. Stack-role mapping: master(1)->active, standby(4) stays standby.
# ---------------------------------------------------------------------------
if grep -q '^ *1000 chassis .*role=active' "$BASH_OUT"; then
    pass "entity 1000 (cswSwitchRole=master/1) is displayed as role=active"
else
    fail "entity 1000 line does not show role=active: $(grep '1000 chassis' "$BASH_OUT" || true)"
fi
if grep -q '^ *2000 chassis .*role=standby' "$BASH_OUT"; then
    pass "entity 2000 (cswSwitchRole=standby/4) is displayed as role=standby"
else
    fail "entity 2000 line does not show role=standby: $(grep '2000 chassis' "$BASH_OUT" || true)"
fi
# Never print the raw, un-mapped CatOS-era enum text "master" as a role.
if grep -qE 'role=master' "$BASH_OUT"; then
    fail "the raw CISCO-STACKWISE-MIB enum text 'master' leaked into the display instead of being mapped to 'active'"
else
    pass "raw enum text 'master' is not printed as a role (mapped to 'active' instead)"
fi

# ---------------------------------------------------------------------------
# 6. Sensor arithmetic: recompute every transceiver sensor reading
#    independently from the raw values walked live from the lab, using
#    awk floating point (a different method from either script's own
#    fixed-point string arithmetic), and compare.
# ---------------------------------------------------------------------------
# entSensorScale (1..17) -> power-of-ten exponent. Not magnitude order in
# Cisco's own enum (exa(14) sorts before peta(15) despite 10^18 > 10^15);
# a case statement, keyed by value, avoids that trap.
scale_exponent() {
    case "$1" in
        1) echo -24 ;; 2) echo -21 ;; 3) echo -18 ;; 4) echo -15 ;;
        5) echo -12 ;; 6) echo -9 ;; 7) echo -6 ;; 8) echo -3 ;; 9) echo 0 ;;
        10) echo 3 ;; 11) echo 6 ;; 12) echo 9 ;; 13) echo 12 ;;
        14) echo 18 ;; 15) echo 15 ;; 16) echo 21 ;; 17) echo 24 ;;
        *) echo 0 ;;
    esac
}

sensor_raw() {
    # $1: entSensorTable column suffix (1=type,2=scale,3=precision,4=value,5=status)
    # $2: entPhysicalIndex
    snmpget -v2c -c public -Oqv -t 2 -r 1 "$AGENT" "1.3.6.1.4.1.9.9.91.1.1.1.1.$1.$2" 2>/dev/null
}

check_sensor() {
    local idx="$1" label="$2"
    local type scale precision value scale_exp unit expected
    type="$(sensor_raw 1 "$idx")"
    scale="$(sensor_raw 2 "$idx")"
    precision="$(sensor_raw 3 "$idx")"
    value="$(sensor_raw 4 "$idx")"
    if [[ -z "$type" || -z "$scale" || -z "$precision" || -z "$value" ]]; then
        fail "could not read raw entSensor* values for entPhysicalIndex $idx from the lab directly"
        return
    fi
    scale_exp="$(scale_exponent "$scale")"
    local extra_exp=0 decimals total_exp
    case "$type" in
        6) extra_exp=3; unit="mW" ;; # watts -> milliwatts (decision 27)
        4) unit="V" ;;
        5) unit="A" ;;
        8) unit="C" ;;
        *)
            fail "$label: unexpected entSensorType $type in the fixture; test does not know how to check it"
            return
            ;;
    esac
    # Independent computation: real floating-point multiplication via awk,
    # deliberately not the fixed-point digit-shift either script uses. The
    # number of decimal places shown is derived from the same total
    # exponent the arithmetic itself uses (scale exponent minus precision,
    # plus the milliwatt shift for watts), not a type-specific guess: this
    # fixture exercises both precision=1 (34.5C) and precision=0 with
    # scale=units (42C, no decimal point at all).
    total_exp=$((scale_exp - precision + extra_exp))
    decimals=$((-total_exp))
    [[ "$decimals" -lt 0 ]] && decimals=0
    expected="$(awk -v v="$value" -v e="$scale_exp" -v p="$precision" -v x="$extra_exp" -v d="$decimals" \
        'BEGIN { printf "%.*f", d, v * (10 ^ e) * (10 ^ (-p)) * (10 ^ x) }')"
    if grep -qF "reading=${expected}${unit} " "$BASH_OUT"; then
        pass "$label (entPhysicalIndex $idx): script prints reading=${expected}${unit}, matching an independent awk recomputation from the raw value=$value scale=$scale precision=$precision"
    else
        fail "$label (entPhysicalIndex $idx): expected reading=${expected}${unit} (independently recomputed from value=$value scale=$scale precision=$precision), not found in $BASH_OUT"
    fi
}

check_sensor 110911 "switch 1 Te1/1/1 rx power"
check_sensor 110912 "switch 1 Te1/1/1 tx power"
check_sensor 110913 "switch 1 Te1/1/1 voltage"
check_sensor 110914 "switch 1 Te1/1/1 bias current"
check_sensor 110915 "switch 1 Te1/1/1 temperature"
check_sensor 210911 "switch 2 Te2/1/1 rx power"
check_sensor 210912 "switch 2 Te2/1/1 tx power"
check_sensor 210913 "switch 2 Te2/1/1 voltage"
check_sensor 210914 "switch 2 Te2/1/1 bias current"
check_sensor 210915 "switch 2 Te2/1/1 temperature"
check_sensor 10001 "switch 1 chassis temperature"
check_sensor 20001 "switch 2 chassis temperature"

# No dBm *reading* anywhere (decision 27: this platform's MIB defines no
# dBm sensor type at all; printing one would be inventing a unit the agent
# never reported). Matched narrowly against "reading=...dBm" rather than
# the bare word "dbm", which also appears in this report's own NOTES
# section explaining why no dBm figure is printed.
if grep -qE 'reading=[^ ]*dBm' "$BASH_OUT"; then
    fail "a dBm reading was printed; CISCO-ENTITY-SENSOR-MIB on this platform has no dBm sensor type (decision 27)"
else
    pass "no dBm reading is printed anywhere in the report"
fi

# ---------------------------------------------------------------------------
# 7. Model, serial and revision per entity — including the one entity this
#    slice's report flags as an upstream rendering hazard (entPhysicalHardwareRev
#    "A0" on the two Fixed Module rows: a printable string that happens to
#    look like a single hex byte).
# ---------------------------------------------------------------------------
if grep -qE '^ *1000 chassis .*model=C9300-48P serial=FCW2140L0GH' "$BASH_OUT"; then
    pass "switch 1 chassis shows model=C9300-48P serial=FCW2140L0GH"
else
    fail "switch 1 chassis line missing expected model/serial: $(grep '1000 chassis' "$BASH_OUT" || true)"
fi
if grep -qE '^ *1001 module .*hw-rev=A0' "$BASH_OUT"; then
    pass "switch 1 Fixed Module (entPhysicalIndex 1001) shows hw-rev=A0, not a hex-decoded 'a0'"
else
    fail "switch 1 Fixed Module line missing expected hw-rev=A0 (or shows the misrendered 'a0'): $(grep '1001 module' "$BASH_OUT" || true)"
fi
if grep -qE '^ *11091 module .*model=SFP-10G-SR serial=AVA21400101' "$BASH_OUT"; then
    pass "the SFP transceiver (entPhysicalIndex 11091) shows model=SFP-10G-SR serial=AVA21400101"
else
    fail "SFP transceiver line missing expected model/serial: $(grep '11091 module' "$BASH_OUT" || true)"
fi

# ---------------------------------------------------------------------------
# 8. Probe, never assume (decision 16): cefcFanTrayOperStatus is genuinely
#    unpopulated on this agent, even though its sibling table
#    (cefcFRUPowerOperStatus) is. Both fan rows must say "unsupported";
#    the populated power-supply rows must not.
# ---------------------------------------------------------------------------
if grep -qE '^ *1020 fan .*fan-status=unsupported' "$BASH_OUT" && grep -qE '^ *2020 fan .*fan-status=unsupported' "$BASH_OUT"; then
    pass "both fan entities report fan-status=unsupported (cefcFanTrayOperStatus genuinely absent from this agent)"
else
    fail "expected fan-status=unsupported on both fan rows: $(grep ' fan ' "$BASH_OUT" || true)"
fi
if grep -qE '^ *1010 powerSupply .*power=on' "$BASH_OUT" && grep -qE '^ *2010 powerSupply .*power=on' "$BASH_OUT"; then
    pass "both power supply entities report power=on (cefcFRUPowerOperStatus IS populated), unlike the fan rows"
else
    fail "expected power=on on both power supply rows: $(grep ' powerSupply ' "$BASH_OUT" || true)"
fi

# ---------------------------------------------------------------------------
# 9. Port-to-ifIndex resolution via entAliasMappingIdentifier.
# ---------------------------------------------------------------------------
if grep -qE '^ *1101 port .*ifIndex=1$' "$BASH_OUT"; then
    pass "port entity 1101 (Gi1/0/1) resolves to ifIndex=1 via entAliasMappingIdentifier"
else
    fail "port entity 1101 does not show the expected ifIndex=1: $(grep '1101 port' "$BASH_OUT" || true)"
fi
if grep -qE '^ *1109 port .*ifIndex=17$' "$BASH_OUT"; then
    pass "port entity 1109 (Te1/1/1) resolves to ifIndex=17 via entAliasMappingIdentifier"
else
    fail "port entity 1109 does not show the expected ifIndex=17: $(grep '1109 port' "$BASH_OUT" || true)"
fi

summary
exit $?
