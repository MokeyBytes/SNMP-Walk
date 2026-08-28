#!/usr/bin/env bash
# Exercises use-cases/system/: the six system-and-hardware cookbook recipes,
# each as a shell script and a Python script, run for real against the
# offline lab (docs/08), not merely inspected.
#
# For every recipe this asserts:
#   - the bash and Python scripts produce byte-identical output against the
#     same agent and credentials
#   - the output is labelled simulated (decision 4)
#   - each recipe's output matches a checked-in golden file (decision 70),
#     since the bash/Python agreement check above cannot see a regression
#     both languages share
#   - the specific claim the recipe makes is independently recomputed here,
#     from a value fetched directly with snmpget, and compared against what
#     the recipe printed, not merely that some expected token appears
#     (decision 41, decision 43): this is what makes the sensor-arithmetic
#     and config-saved checks below mutation-proof
#   - `shellcheck` is clean on every .sh file in the directory, `ruff` is
#     clean on every .py file
#   - the citation checker still passes with these files in place
#
# Requires `lab/lab.sh`; starts and stops its own copy of the lab, on
# LAB_HOST:LAB_PORT (decision 54; same defaults as lab/lab.sh itself: 127.0.0.1:11161),
# so it does not depend on another process having started one first.
#
# Requires bash 4 or newer for the associative arrays used below (decision
# 48, guarded the same way tests/test_lab.sh is): this line and the check
# just below it are the only part of this file also written to parse under
# bash 3.2, so an old shell reports the problem in plain English instead of
# dying on a syntax it doesn't know.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "test_use_cases_system.sh requires bash 4 or newer (it uses associative arrays)." >&2
    echo "This shell is ${BASH_VERSION:-not bash}." >&2
    echo "Run it under bash 4+ instead, for example RHEL's default /bin/bash, or any" >&2
    echo "bash 4+ binary already on this machine: /path/to/bash4+ $0" >&2
    exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RECIPE_DIR="$REPO_ROOT/use-cases/system"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="${LAB_HOST:-127.0.0.1}"
LAB_PORT="${LAB_PORT:-11161}"
AGENT="${LAB_HOST}:${LAB_PORT}"

FAILURES=0
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_use_cases_system.XXXXXX")"

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

lab_is_up=0
# shellcheck disable=SC2329 # only reachable via the trap below
cleanup() {
    rm -rf "$WORK_DIR"
    if [[ "$lab_is_up" -eq 1 ]]; then
        "$LAB_SH" down >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

RECIPES=(
    01-system-identity
    02-uptime-reboot
    03-cpu-memory
    04-environmentals
    05-optics
    06-config-saved
)

GOLDEN_DIR="$SCRIPT_DIR/use-cases-system-expected"

# Strips the "AGENT" host:port each recipe prints on its own first line
# down to a fixed placeholder, since a golden file must compare equal
# regardless of which host/port a given run used.
normalize_report() {
    sed -E 's/[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]+/<host>:<port>/'
}

echo "=== every recipe file exists, in both languages, plus the shared helpers and README ==="
missing=0
for name in "${RECIPES[@]}"; do
    for ext in sh py; do
        if [[ ! -f "$RECIPE_DIR/$name.$ext" ]]; then
            fail "$RECIPE_DIR/$name.$ext does not exist"
            missing=1
        fi
    done
done
for extra in _recipe_lib.sh _recipe_lib.py README.md; do
    if [[ ! -f "$RECIPE_DIR/$extra" ]]; then
        fail "$RECIPE_DIR/$extra does not exist"
        missing=1
    fi
done
for name in "${RECIPES[@]}"; do
    if [[ ! -f "$GOLDEN_DIR/$name.expected" ]]; then
        fail "$GOLDEN_DIR/$name.expected does not exist"
        missing=1
    fi
done
if [[ "$missing" -eq 0 ]]; then
    pass "all twelve recipe scripts, both shared helpers, the README, and all six golden files exist"
else
    echo "FATAL: use-cases/system/ is incomplete; skipping the rest of this suite." >&2
    exit 1
fi

echo
echo "=== shellcheck is clean on every .sh file ==="
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck --shell=bash "$RECIPE_DIR"/*.sh; then
        pass "shellcheck clean on use-cases/system/*.sh"
    else
        fail "shellcheck reported findings against use-cases/system/*.sh"
    fi
else
    fail "shellcheck is not on PATH; cannot verify the shell recipes are clean"
fi

echo
echo "=== ruff is clean on every .py file ==="
if command -v ruff >/dev/null 2>&1; then
    if ruff check "$RECIPE_DIR"/*.py; then
        pass "ruff clean on use-cases/system/*.py"
    else
        fail "ruff reported findings against use-cases/system/*.py"
    fi
else
    fail "ruff is not on PATH; cannot verify the Python recipes are clean"
fi

echo
echo "=== the citation checker passes with these files in place ==="
# No `git add` here: tests/check_oid_citations.py already scopes itself to
# tracked files plus untracked-but-not-ignored ones (`git ls-files --cached
# --others --exclude-standard`), so staging first is unnecessary and would
# silently stage whatever else is sitting in the operator's working copy.
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT"; then
    pass "tests/check_oid_citations.py passes with use-cases/system/ in place"
else
    fail "tests/check_oid_citations.py failed against use-cases/system/"
fi

echo
echo "=== starting the offline lab on ${AGENT} ==="
"$LAB_SH" down >/dev/null 2>&1 || true
if "$LAB_SH" up; then
    lab_is_up=1
    pass "lab/lab.sh up"
else
    fail "lab/lab.sh up did not succeed"
    echo "FATAL: cannot run the recipes without the lab. Stopping here." >&2
    exit 1
fi

CREDS_FILE="$WORK_DIR/lab-creds.env"
cat > "$CREDS_FILE" <<'EOF'
SNMP_VERSION=2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$CREDS_FILE"

run_recipe() {
    # $1 = recipe name, $2 = sh|py, prints stdout, fails the calling test on
    # a non-zero exit.
    local name="$1" ext="$2" out status
    if [[ "$ext" == sh ]]; then
        out="$(bash "$RECIPE_DIR/$name.sh" "$AGENT" "$CREDS_FILE" 2>"$WORK_DIR/$name.$ext.stderr")"
    else
        out="$(python3 "$RECIPE_DIR/$name.py" "$AGENT" "$CREDS_FILE" 2>"$WORK_DIR/$name.$ext.stderr")"
    fi
    status=$?
    if [[ "$status" -ne 0 ]]; then
        fail "$name.$ext exited $status: $(cat "$WORK_DIR/$name.$ext.stderr")"
        return 1
    fi
    printf '%s' "$out"
}

echo
echo "=== each recipe: bash and Python produce byte-identical output, labelled simulated ==="
declare -A OUT
declare -A PY_OUT
for name in "${RECIPES[@]}"; do
    sh_out="$(run_recipe "$name" sh)" || continue
    py_out="$(run_recipe "$name" py)" || continue
    OUT["$name"]="$sh_out"
    PY_OUT["$name"]="$py_out"
    if [[ "$sh_out" == "$py_out" ]]; then
        pass "$name: bash and Python agree"
    else
        fail "$name: bash and Python disagree
--- bash ---
$sh_out
--- python ---
$py_out"
    fi
    if [[ -z "$sh_out" ]]; then
        fail "$name: produced no output at all"
    elif [[ "$sh_out" == *"This output is from the offline lab"* ]]; then
        pass "$name: labelled simulated (decision 4)"
    else
        fail "$name: does not carry the simulated-output notice"
    fi
done

echo
echo "=== each recipe's output matches its checked-in golden file (decision 70) ==="
# The bash/Python agreement check above is blind by construction to a
# regression both languages share: they were built from one reading of
# the same MIBs, and a mutation applied identically to both leaves that
# check green (round-1 review, both axes). Each recipe's output is
# diffed against a fixed baseline neither script's own author wrote
# alongside it, which is the seam that check cannot see through.
for name in "${RECIPES[@]}"; do
    golden="$GOLDEN_DIR/$name.expected"
    sh_out="${OUT[$name]:-}"
    py_out="${PY_OUT[$name]:-}"
    if [[ -z "$sh_out" || -z "$py_out" ]]; then
        fail "$name: no captured output to compare against $golden (recipe run failed above)"
        continue
    fi
    if diff -u <(printf '%s\n' "$sh_out" | normalize_report) <(normalize_report < "$golden") \
        >"$WORK_DIR/$name.sh.golden.diff"; then
        pass "$name.sh: output matches $golden"
    else
        fail "$name.sh: output differs from $golden:
$(cat "$WORK_DIR/$name.sh.golden.diff")"
    fi
    if diff -u <(printf '%s\n' "$py_out" | normalize_report) <(normalize_report < "$golden") \
        >"$WORK_DIR/$name.py.golden.diff"; then
        pass "$name.py: output matches $golden"
    else
        fail "$name.py: output differs from $golden:
$(cat "$WORK_DIR/$name.py.golden.diff")"
    fi
done

echo
echo "=== recipe 1 (system identity): sysObjectID decodes to the cited product identity ==="
if [[ "${OUT[01-system-identity]:-}" == *"CISCO-PRODUCTS-MIB::ciscoCat9300FixedSwitchStack"* ]]; then
    pass "sysObjectID decoded to the CISCO-PRODUCTS-MIB identity reference/oids.csv cites"
else
    fail "sysObjectID was not decoded to the expected cited product identity"
fi

echo
echo "=== recipe 2 (uptime): the printed human duration matches an independent recompute ==="
raw_uptime="$(snmpget -v2c -c public -Oqvt "$AGENT" 1.3.6.1.2.1.1.3.0 2>/dev/null)"
if [[ "$raw_uptime" =~ ^[0-9]+$ ]]; then
    expected_human="$(awk -v raw="$raw_uptime" 'BEGIN {
        s = int(raw / 100)
        d = int(s / 86400)
        h = int((s % 86400) / 3600)
        m = int((s % 3600) / 60)
        sec = s % 60
        printf "%d day(s), %02d:%02d:%02d", d, h, m, sec
    }')"
    if [[ "${OUT[02-uptime-reboot]:-}" == *"sysUpTime (human): $expected_human"* ]]; then
        pass "human uptime ($expected_human) matches an independently recomputed value"
    else
        fail "human uptime did not match an independent recompute of $raw_uptime centiseconds (expected '$expected_human')"
    fi
else
    fail "could not fetch a numeric sysUpTime from the lab to recompute against"
fi

echo
echo "=== recipe 3 (CPU/memory): memory-pool percentage matches an independent recompute, legacy MIB reported unsupported ==="
if [[ "${OUT[03-cpu-memory]:-}" == *"unsupported: agent does not implement CISCO-MEMORY-POOL-MIB"* ]]; then
    pass "CISCO-MEMORY-POOL-MIB reported unsupported (this lab omits it on purpose)"
else
    fail "CISCO-MEMORY-POOL-MIB was not reported unsupported"
fi
used="$(snmpget -v2c -c public -Oqvet "$AGENT" 1.3.6.1.4.1.9.9.221.1.1.1.1.7.1000.1 2>/dev/null)"
free="$(snmpget -v2c -c public -Oqvet "$AGENT" 1.3.6.1.4.1.9.9.221.1.1.1.1.8.1000.1 2>/dev/null)"
if [[ "$used" =~ ^[0-9]+$ && "$free" =~ ^[0-9]+$ ]]; then
    expected_pct="$(awk -v u="$used" -v f="$free" 'BEGIN { t = u + f; scaled = int(u * 10000 / t); printf "%d.%02d", int(scaled/100), scaled%100 }')"
    if [[ "${OUT[03-cpu-memory]:-}" == *"used $used bytes, free $free bytes"*"${expected_pct}% used"* ]]; then
        pass "memory-pool percentage ($expected_pct%) matches an independently recomputed value"
    else
        fail "memory-pool percentage did not match an independent recompute (expected ${expected_pct}% for used=$used free=$free)"
    fi
else
    fail "could not fetch numeric used/free memory-pool values from the lab to recompute against"
fi

echo
echo "=== recipe 4 (environmentals): power supplies report a real status, fan status is honestly unsupported ==="
if [[ "${OUT[04-environmentals]:-}" == *"Power Supply A (entPhysicalIndex 1010): on"* ]]; then
    pass "power supply 1010 reports the cited cefcFRUPowerOperStatus label"
else
    fail "power supply 1010's status line was not as expected"
fi
if [[ "${OUT[04-environmentals]:-}" == *"cefcFanTrayOperStatus is unsupported on this agent"* ]]; then
    pass "fan status is reported unsupported rather than invented (this lab omits cefcFanTrayOperStatus on purpose)"
else
    fail "fan status was not reported unsupported"
fi
if [[ "${OUT[04-environmentals]:-}" == *"unsupported: agent does not implement CISCO-ENVMON-MIB"* ]]; then
    pass "legacy CISCO-ENVMON-MIB path reported unsupported (this lab omits it on purpose)"
else
    fail "legacy CISCO-ENVMON-MIB path was not reported unsupported"
fi

echo
echo "=== recipe 5 (optics): sensor arithmetic matches an independent recompute, and no dBm figure is ever printed ==="
raw_value="$(snmpget -v2c -c public -Oqvet "$AGENT" 1.3.6.1.4.1.9.9.91.1.1.1.1.4.110911 2>/dev/null)"
raw_scale="$(snmpget -v2c -c public -Oqvet "$AGENT" 1.3.6.1.4.1.9.9.91.1.1.1.1.2.110911 2>/dev/null)"
raw_precision="$(snmpget -v2c -c public -Oqvet "$AGENT" 1.3.6.1.4.1.9.9.91.1.1.1.1.3.110911 2>/dev/null)"
if [[ "$raw_value" =~ ^-?[0-9]+$ && "$raw_scale" =~ ^[0-9]+$ && "$raw_precision" =~ ^[0-9]+$ ]]; then
    printf '%s' "${OUT[05-optics]:-}" > "$WORK_DIR/optics-output.txt"
    # Independent recompute (decision 41/43): floating point, not the
    # production code's exact-decimal technique, so this catches a broken
    # formula rather than a broken implementation of the same formula. The
    # captured output is read from a file over stdin, never interpolated
    # into the Python source, so nothing in it can be misread as syntax.
    if python3 -c '
import re, sys
raw, scale, precision = (int(x) for x in sys.argv[1:4])
exponent = (scale - 9) * 3
expected = raw * (10.0 ** exponent) * (10.0 ** -precision)
text = sys.stdin.read()
m = re.search(r"rx power: watts, ([0-9.]+) W", text)
sys.exit(0 if m and abs(float(m.group(1)) - expected) < 1e-9 else 1)
' "$raw_value" "$raw_scale" "$raw_precision" < "$WORK_DIR/optics-output.txt"; then
        pass "rx power reading matches an independently recomputed value"
    else
        fail "rx power reading did not match an independent recompute of raw=$raw_value scale=$raw_scale precision=$raw_precision"
    fi
else
    fail "could not fetch numeric entSensorValue/Scale/Precision from the lab to recompute against"
fi
if [[ "${OUT[05-optics]:-}" == *[0-9]" dBm"* ]]; then
    fail "a dBm figure was printed; decision 27 says this MIB has no dBm type and none should ever be shown"
else
    pass "no dBm figure was printed anywhere in the output"
fi

echo
echo "=== recipe 6 (config saved): unsaved-change verdict matches an independent recompute ==="
changed="$(snmpget -v2c -c public -Oqvt "$AGENT" 1.3.6.1.4.1.9.9.43.1.1.1.0 2>/dev/null)"
saved="$(snmpget -v2c -c public -Oqvt "$AGENT" 1.3.6.1.4.1.9.9.43.1.1.2.0 2>/dev/null)"
if [[ "$changed" =~ ^[0-9]+$ && "$saved" =~ ^[0-9]+$ ]]; then
    if [[ "$changed" -gt "$saved" ]]; then
        expected_verdict="unsaved changes exist"
    else
        expected_verdict="no unsaved changes detected"
    fi
    if [[ "${OUT[06-config-saved]:-}" == *"VERDICT: $expected_verdict"* ]]; then
        pass "verdict ('$expected_verdict') matches an independent comparison of $changed vs $saved"
    else
        fail "verdict did not match an independent comparison of ccmHistoryRunningLastChanged=$changed against ccmHistoryRunningLastSaved=$saved (expected '$expected_verdict')"
    fi
    if [[ "$changed" -gt "$saved" ]]; then
        pass "this lab's fixture has the deliberately unsaved change (decision: config-saved recipe must catch it)"
    fi
else
    fail "could not fetch numeric ccmHistoryRunningLastChanged/LastSaved from the lab to recompute against"
fi

echo
echo "=== stopping the lab ==="
if "$LAB_SH" down; then
    lab_is_up=0
    pass "lab/lab.sh down"
else
    fail "lab/lab.sh down did not succeed"
fi

echo
if [[ "$FAILURES" -eq 0 ]]; then
    echo "PASS: all use-cases/system/ checks passed."
    exit 0
else
    echo "FAIL: $FAILURES check(s) failed."
    exit 1
fi
