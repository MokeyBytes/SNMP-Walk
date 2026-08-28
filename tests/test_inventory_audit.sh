#!/usr/bin/env bash
# Exercises scripts/inventory-audit.sh and scripts/inventory-audit.py against
# the offline lab (docs/11-inventory-audit.md).
#
# What this proves, and how each check would go red if the thing it
# protects were broken (decisions 41, 43; this file's own mutation run is
# recorded in this slice's build report, not repeated here as code):
#
#   - each implementation's report matches a checked-in expected report,
#     tests/inventory-audit.expected (decision 70): diffed directly, so a
#     regression both implementations share, one neither language's own
#     "does the other implementation agree" check can see, still goes red.
#     The bash and Python implementations are also diffed directly against
#     each other, as a second, independent check.
#   - the containment tree is really reconstructed from
#     entPhysicalContainedIn, not assumed flat or fixed-depth: checked by
#     asserting specific parent/child indentation relationships and that
#     the tree has exactly one root (decision 46's single-rooted promise).
#     Flattening the tree, or hardcoding a depth, breaks these.
#   - every entity the agent returned is reachable from that root
#     (decision 69): a second lab instance, seeded from a copy of the
#     tracked fixture with one entPhysicalContainedIn row repointed at a
#     nonexistent parent, proves the orphaned entities are named on
#     stderr rather than silently dropped.
#   - the stack-role mapping (master->active, standby stays standby) is
#     really applied, not just echoing CISCO-STACKWISE-MIB's own raw
#     enum text: checked against both stack members' known roles.
#   - the sensor arithmetic (value x 10^scale x 10^-precision) is really
#     computed, not hardcoded: this test recomputes every one of the ten
#     transceiver sensor readings independently, with awk floating-point
#     division, from the raw entSensorType/Scale/Precision/Value walked
#     live from the lab, and compares against what each script printed on
#     that specific entity's own line, so two same-unit sensors trading
#     readings cannot pass by both appearing somewhere in the file.
#     Corrupting the formula in either script disagrees with this
#     independently-computed expectation and goes red.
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
GOLDEN="$SCRIPT_DIR/inventory-audit.expected"
ENUMS_CSV="$REPO_ROOT/reference/enums.csv"
FIXTURE="$REPO_ROOT/lab/data/c9300-stack.snmprec"
SNMPSIM="$REPO_ROOT/lab/.venv/bin/snmpsim-command-responder"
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
MUT_PID=""

# shellcheck disable=SC2329 # invoked indirectly, via the trap just below
cleanup() {
    if [[ "$LAB_STARTED" -eq 1 ]]; then
        LAB_PORT="$LAB_PORT" "$LAB_SH" down >/dev/null 2>&1 || true
    fi
    if [[ -n "$MUT_PID" ]] && kill -0 "$MUT_PID" 2>/dev/null; then
        kill "$MUT_PID" 2>/dev/null || true
        wait "$MUT_PID" 2>/dev/null || true
    fi
    rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

# normalize_report: strips the "Agent: host:port" line down to a fixed
# placeholder, since tests/inventory-audit.expected must compare equal
# regardless of which host/port this run used.
normalize_report() {
    sed -E 's/^Agent: .*/Agent: <host>:<port>/'
}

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
    echo "UNVERIFIED: pysnmp is not installed under $PYTHON_BIN (pip install -r requirements.txt)." >&2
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
# 3. Each implementation's report matches the checked-in expected report
#    (decision 70). This is the seam the plan names: a regression both
#    implementations share, one that step 4's cross-language diff cannot
#    see because both scripts were written from the same reading of the
#    same MIBs, still shows up here as a diff against a fixed baseline
#    neither script's own author wrote alongside it.
# ---------------------------------------------------------------------------
if [[ ! -f "$GOLDEN" ]]; then
    fail "tests/inventory-audit.expected does not exist at $GOLDEN"
else
    if diff -u <(normalize_report <"$BASH_OUT") <(normalize_report <"$GOLDEN") >"$WORK_DIR/golden_bash.diff"; then
        pass "inventory-audit.sh output matches tests/inventory-audit.expected"
    else
        fail "inventory-audit.sh output differs from tests/inventory-audit.expected:
$(cat "$WORK_DIR/golden_bash.diff")"
    fi
    if diff -u <(normalize_report <"$PY_OUT") <(normalize_report <"$GOLDEN") >"$WORK_DIR/golden_py.diff"; then
        pass "inventory-audit.py output matches tests/inventory-audit.expected"
    else
        fail "inventory-audit.py output differs from tests/inventory-audit.expected:
$(cat "$WORK_DIR/golden_py.diff")"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Byte-identical output between the two implementations, as a second,
#    independent check alongside step 3's golden-file comparison.
# ---------------------------------------------------------------------------
if diff -u "$BASH_OUT" "$PY_OUT" >"$WORK_DIR/diff.txt"; then
    pass "inventory-audit.sh and inventory-audit.py produce byte-identical output"
else
    fail "bash and python output differ:
$(cat "$WORK_DIR/diff.txt")"
fi

# ---------------------------------------------------------------------------
# 5. The containment tree is really reconstructed, not assumed flat.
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
# 6. Stack-role mapping: master(1)->active, standby(4) stays standby.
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
# 7. Sensor arithmetic: recompute every transceiver sensor reading
#    independently from the raw values walked live from the lab, using
#    awk floating point (a different method from either script's own
#    fixed-point string arithmetic), and compare.
# ---------------------------------------------------------------------------
# entSensorScale -> power-of-ten exponent, standard SI prefix meanings not
# sourced from any MIB. The value-to-label correspondence itself comes
# from reference/enums.csv, read fresh here rather than copied, so this
# independent recomputation cannot silently drift from the same table
# both scripts read at runtime; only the label-to-exponent step (SI
# prefix arithmetic, not a MIB fact) is a case statement. Cisco's own
# enum is not magnitude order (exa sorts before peta despite 10^18 >
# 10^15), so keying by label rather than the raw value sidesteps that.
scale_exponent() {
    local label
    label="$(awk -F',' -v o="entSensorScale" -v v="$1" \
        'NR>1 && $2==o && $3==v { print $4; exit }' "$ENUMS_CSV")"
    case "$label" in
        yocto) echo -24 ;; zepto) echo -21 ;; atto) echo -18 ;; femto) echo -15 ;;
        pico) echo -12 ;; nano) echo -9 ;; micro) echo -6 ;; milli) echo -3 ;;
        units) echo 0 ;; kilo) echo 3 ;; mega) echo 6 ;; giga) echo 9 ;;
        tera) echo 12 ;; peta) echo 15 ;; exa) echo 18 ;; zetta) echo 21 ;;
        yotta) echo 24 ;; *) echo 0 ;;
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
    # Anchored to entPhysicalIndex idx's own line, not grepped across the
    # whole report: two same-unit sensors (rx and tx power are both
    # watts(6)) trading readings would otherwise still find the expected
    # string somewhere in the file, on the *other* sensor's line, and
    # pass regardless.
    local entity_line
    entity_line="$(grep -E "^ *${idx} sensor " "$BASH_OUT" || true)"
    if [[ -z "$entity_line" ]]; then
        fail "$label (entPhysicalIndex $idx): no sensor line found in the report for this entity"
    elif [[ "$entity_line" == *"reading=${expected}${unit} "* ]]; then
        pass "$label (entPhysicalIndex $idx): its own line shows reading=${expected}${unit}, matching an independent awk recomputation from the raw value=$value scale=$scale precision=$precision"
    else
        fail "$label (entPhysicalIndex $idx): expected reading=${expected}${unit} on this entity's own line (independently recomputed from value=$value scale=$scale precision=$precision), got: $entity_line"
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
# 8. Model, serial and revision per entity, including entPhysicalHardwareRev
#    "A0" on the two Fixed Module rows: a printable string that happens to
#    look like a single hex byte, and must render as text, not as a
#    hex-decoded byte.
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
# 9. Probe, never assume (decision 16): cefcFanTrayOperStatus is genuinely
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
# 10. Port-to-ifIndex resolution via entAliasMappingIdentifier.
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

# ---------------------------------------------------------------------------
# 11. Unreachable entities from a broken containment chain (decision 69):
#     an entity whose entPhysicalContainedIn names a parent that itself
#     never renders must be named on stderr, not silently dropped. A
#     second, independent lab instance is seeded from a copy of the
#     tracked fixture with entPhysicalIndex 1001's own entPhysicalContainedIn
#     row repointed at a nonexistent parent (99999), orphaning entity 1001
#     and its whole subtree: 8 ports, 2 more ports, an SFP module, and 5
#     sensors, 17 entities in all.
# ---------------------------------------------------------------------------
MUT_PORT=$((LAB_PORT + 1000))
MUT_AGENT="${LAB_HOST}:${MUT_PORT}"
MUT_SERVE_DIR="$WORK_DIR/mutated-lab/serve"
MUT_LOG="$WORK_DIR/mutated-lab/lab.log"
mkdir -p "$MUT_SERVE_DIR"
sed 's/^1\.3\.6\.1\.2\.1\.47\.1\.1\.1\.1\.4\.1001|2|1000$/1.3.6.1.2.1.47.1.1.1.1.4.1001|2|99999/' \
    "$FIXTURE" > "$MUT_SERVE_DIR/public.snmprec"

if [[ "$(grep -c '|99999$' "$MUT_SERVE_DIR/public.snmprec")" -ne 1 ]]; then
    fail "the mutated fixture for decision 69's check does not have exactly one repointed row; the sed pattern no longer matches $FIXTURE"
elif [[ ! -x "$SNMPSIM" ]]; then
    fail "decision 69's check needs $SNMPSIM (created by lab/lab.sh's first 'up'), which is not present"
else
    "$SNMPSIM" \
        "--data-dir=$MUT_SERVE_DIR" \
        "--cache-dir=$WORK_DIR/mutated-lab/cache" \
        "--agent-udpv4-endpoint=${MUT_AGENT}" \
        >"$MUT_LOG" 2>&1 &
    MUT_PID=$!

    mut_lab_up=0
    tries=20
    while (( tries > 0 )); do
        if snmpget -v2c -c public -t 1 -r 0 -Oqv "$MUT_AGENT" 1.3.6.1.2.1.1.1.0 >/dev/null 2>&1; then
            mut_lab_up=1
            break
        fi
        tries=$((tries - 1))
        sleep 0.25
    done

    if [[ "$mut_lab_up" -ne 1 ]]; then
        fail "the mutated-fixture lab instance for decision 69's check did not answer on $MUT_AGENT; see $MUT_LOG"
    else
        MUT_BASH_OUT="$WORK_DIR/mut_bash.out"
        MUT_BASH_ERR="$WORK_DIR/mut_bash.err"
        "$INVENTORY_SH" "$CREDS" "$LAB_HOST" "$MUT_PORT" >"$MUT_BASH_OUT" 2>"$MUT_BASH_ERR" || true
        if grep -q 'unreachable from the root' "$MUT_BASH_ERR" && grep -q '1001' "$MUT_BASH_ERR"; then
            pass "inventory-audit.sh names entity 1001 as unreachable on stderr against the broken-chain fixture"
        else
            fail "inventory-audit.sh did not name entity 1001 as unreachable against the broken-chain fixture: $(cat "$MUT_BASH_ERR")"
        fi
        if grep -qE '^ *1001 module ' "$MUT_BASH_OUT"; then
            fail "inventory-audit.sh still rendered entity 1001 even though its entPhysicalContainedIn now points at a nonexistent parent"
        else
            pass "inventory-audit.sh's rendered tree no longer contains entity 1001, whose parent is unreachable"
        fi

        if [[ "$PYSNMP_AVAILABLE" -eq 1 ]]; then
            MUT_PY_OUT="$WORK_DIR/mut_py.out"
            MUT_PY_ERR="$WORK_DIR/mut_py.err"
            "$PYTHON_BIN" "$INVENTORY_PY" "$CREDS" "$LAB_HOST" "$MUT_PORT" >"$MUT_PY_OUT" 2>"$MUT_PY_ERR" || true
            if grep -q 'unreachable from the root' "$MUT_PY_ERR" && grep -q '1001' "$MUT_PY_ERR"; then
                pass "inventory-audit.py names entity 1001 as unreachable on stderr against the broken-chain fixture"
            else
                fail "inventory-audit.py did not name entity 1001 as unreachable against the broken-chain fixture: $(cat "$MUT_PY_ERR")"
            fi
            if grep -qE '^ *1001 module ' "$MUT_PY_OUT"; then
                fail "inventory-audit.py still rendered entity 1001 even though its entPhysicalContainedIn now points at a nonexistent parent"
            else
                pass "inventory-audit.py's rendered tree no longer contains entity 1001, whose parent is unreachable"
            fi
        fi
    fi

    if [[ -n "$MUT_PID" ]] && kill -0 "$MUT_PID" 2>/dev/null; then
        kill "$MUT_PID" 2>/dev/null || true
        wait "$MUT_PID" 2>/dev/null || true
    fi
    MUT_PID=""
fi

summary
exit $?
