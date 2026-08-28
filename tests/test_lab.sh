#!/usr/bin/env bash
# Exercises the offline lab as a real client against a real agent: starts
# it, walks it with net-snmp, and stops it again. This is the slice 2 seam
# eight later slices are verified against, so this test is deliberately
# not a mock of any of it.
#
# Every assertion below checks a relationship a later slice actually
# joins on, not just that the lab is "up" and answering something: a
# fixture that has lost every ENTITY-MIB row, or that points a PoE port at
# an entPhysicalIndex that does not exist, must fail here, not eight
# slices downstream (decisions 41, 45, 46).
#
# Requires net-snmp's snmpget/snmpbulkwalk and python3 on PATH. Cleans up
# the lab on any exit path, including a failed assertion.
#
# Requires bash 4 or newer: the assertions below use associative arrays
# and mapfile, neither of which bash 3.2 has. RHEL, the primary target,
# ships bash 4 or 5 by default, so this is stated rather than avoided
# (decision 48). The guard just below this comment is the only part of
# this file written to also parse under bash 3.2, so it can report that
# plainly instead of the shell dying on a syntax it doesn't know.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "test_lab.sh requires bash 4 or newer (it uses associative arrays and mapfile)." >&2
    echo "This shell is ${BASH_VERSION:-not bash}." >&2
    echo "Run it under bash 4+ instead, for example RHEL's default /bin/bash, or any" >&2
    echo "bash 4+ binary already on this machine: /path/to/bash4+ $0" >&2
    exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="11161"
AGENT="${LAB_HOST}:${LAB_PORT}"
COMMUNITY="public"
SNMP_OPTS=(-v2c -c "$COMMUNITY" -t 2 -r 2)

# Numeric OID prefixes this test walks or joins against. Every one of
# these is a citied object in reference/oids.csv; this test does not
# introduce an OID of its own, only reads ones the fixture already prints.
OID_IF_INDEX="1.3.6.1.2.1.2.2.1.1"
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_DOT1D_BASE_PORT_IF_INDEX="1.3.6.1.2.1.17.1.4.1.2"
OID_ENT_PHYSICAL_CLASS="1.3.6.1.2.1.47.1.1.1.1.5"
OID_ENT_PHYSICAL_CONTAINED_IN="1.3.6.1.2.1.47.1.1.1.1.4"
OID_ENT_ALIAS_MAPPING_IDENTIFIER="1.3.6.1.2.1.47.1.3.2.1.2"
OID_CPE_EXT_PSE_PORT_ENT_PHY_INDEX="1.3.6.1.4.1.9.9.402.1.2.1.11"
OID_CPE_EXT_PSE_PORT_PWR_ALLOCATED="1.3.6.1.4.1.9.9.402.1.2.1.7"
OID_CPE_EXT_PSE_PORT_PWR_CONSUMPTION="1.3.6.1.4.1.9.9.402.1.2.1.9"
OID_PETH_PSE_PORT_ADMIN_ENABLE="1.3.6.1.2.1.105.1.1.1.3"
OID_CSW_SWITCH_ROLE="1.3.6.1.4.1.9.9.500.1.2.1.1.3"
OID_CCM_RUNNING_LAST_CHANGED="1.3.6.1.4.1.9.9.43.1.1.1.0"
OID_CCM_RUNNING_LAST_SAVED="1.3.6.1.4.1.9.9.43.1.1.2.0"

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

# Walks OID_PREFIX and prints "<trailing-instance-arcs> <value>" per row,
# stripping the leading dot net-snmp's -Oqn puts on the OID.
walk_instance_value() {
    local oid_prefix="$1"
    snmpbulkwalk "${SNMP_OPTS[@]}" -Oqn "$AGENT" "$oid_prefix" 2>/dev/null \
        | sed "s#^\.${oid_prefix//./\\.}\.##"
}

echo "=== every OID in the fixture is cited (checked before the lab starts, so no runtime artifact can be in scope) ==="
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT"; then
    pass "citation check passed"
else
    fail "citation check failed"
fi

echo "=== starting from a cold stop, in case a previous run left the lab up ==="
"$LAB_SH" down >/dev/null 2>&1 || true

echo "=== lab up ==="
if ! "$LAB_SH" up; then
    fail "lab/lab.sh up did not succeed"
    exit 1
fi

echo "=== snmpwalk returns the simulated Catalyst 9300 stack sysDescr ==="
SYSDESCR="$(snmpget "${SNMP_OPTS[@]}" -Oqv "$AGENT" 1.3.6.1.2.1.1.1.0 2>&1)"
if [[ "$SYSDESCR" == *"Catalyst 9300"* ]]; then
    pass "sysDescr names the Catalyst 9300 stack: $SYSDESCR"
else
    fail "sysDescr did not mention Catalyst 9300; got: $SYSDESCR"
fi

echo "=== ifTable has exactly 22 rows (16 access + 4 uplinks + Po1 + Vlan1) ==="
mapfile -t IF_DESCR_ROWS < <(walk_instance_value "$OID_IF_DESCR")
IF_ROWS="${#IF_DESCR_ROWS[@]}"
if [[ "$IF_ROWS" -eq 22 ]]; then
    pass "ifTable has exactly 22 rows"
else
    fail "ifTable has $IF_ROWS row(s), expected exactly 22"
fi
mapfile -t IF_INDEXES < <(walk_instance_value "$OID_IF_INDEX" | awk '{print $2}')
declare -A IF_INDEX_SET=()
for value in "${IF_INDEXES[@]}"; do
    IF_INDEX_SET["$value"]=1
done

echo "=== ENTITY-MIB rows are present ==="
mapfile -t ENTITY_CLASS_ROWS < <(walk_instance_value "$OID_ENT_PHYSICAL_CLASS")
if [[ "${#ENTITY_CLASS_ROWS[@]}" -gt 0 ]]; then
    pass "entPhysicalClass returned ${#ENTITY_CLASS_ROWS[@]} row(s)"
else
    fail "entPhysicalClass returned no rows; ENTITY-MIB is missing from the fixture"
fi
declare -A ENTITY_INDEX_SET=()
for row in "${ENTITY_CLASS_ROWS[@]}"; do
    ENTITY_INDEX_SET["${row%% *}"]=1
done

echo "=== every entPhysicalContainedIn value resolves to an existing entPhysicalIndex (0, the tree's root marker, is not looked up) ==="
mapfile -t CONTAINED_IN_ROWS < <(walk_instance_value "$OID_ENT_PHYSICAL_CONTAINED_IN")
if [[ "${#CONTAINED_IN_ROWS[@]}" -eq 0 ]]; then
    fail "entPhysicalContainedIn returned no rows to check"
else
    dangling=0
    for row in "${CONTAINED_IN_ROWS[@]}"; do
        target="${row##* }"
        if [[ "$target" == "0" ]]; then
            continue
        fi
        if [[ -z "${ENTITY_INDEX_SET[$target]:-}" ]]; then
            fail "entPhysicalContainedIn row '$row' points at entPhysicalIndex $target, which does not exist"
            dangling=$((dangling + 1))
        fi
    done
    if [[ "$dangling" -eq 0 ]]; then
        pass "all ${#CONTAINED_IN_ROWS[@]} entPhysicalContainedIn values resolve to a real entPhysicalIndex or 0"
    fi
fi

echo "=== PoE rows are present ==="
mapfile -t POE_ADMIN_ROWS < <(walk_instance_value "$OID_PETH_PSE_PORT_ADMIN_ENABLE")
if [[ "${#POE_ADMIN_ROWS[@]}" -gt 0 ]]; then
    pass "pethPsePortAdminEnable returned ${#POE_ADMIN_ROWS[@]} row(s)"
else
    fail "pethPsePortAdminEnable returned no rows; PoE is missing from the fixture"
fi

echo "=== every dot1dBasePortIfIndex value resolves to an existing ifIndex ==="
mapfile -t BASE_PORT_ROWS < <(walk_instance_value "$OID_DOT1D_BASE_PORT_IF_INDEX")
if [[ "${#BASE_PORT_ROWS[@]}" -eq 0 ]]; then
    fail "dot1dBasePortIfIndex returned no rows to check"
else
    dangling=0
    for row in "${BASE_PORT_ROWS[@]}"; do
        target="${row##* }"
        if [[ -z "${IF_INDEX_SET[$target]:-}" ]]; then
            fail "dot1dBasePortIfIndex row '$row' points at ifIndex $target, which does not exist"
            dangling=$((dangling + 1))
        fi
    done
    if [[ "$dangling" -eq 0 ]]; then
        pass "all ${#BASE_PORT_ROWS[@]} dot1dBasePortIfIndex values resolve to a real ifIndex"
    fi
fi

echo "=== every cpeExtPsePortEntPhyIndex value resolves to an existing entPhysicalIndex ==="
mapfile -t PSE_PHY_ROWS < <(walk_instance_value "$OID_CPE_EXT_PSE_PORT_ENT_PHY_INDEX")
if [[ "${#PSE_PHY_ROWS[@]}" -eq 0 ]]; then
    fail "cpeExtPsePortEntPhyIndex returned no rows to check"
else
    dangling=0
    for row in "${PSE_PHY_ROWS[@]}"; do
        target="${row##* }"
        if [[ -z "${ENTITY_INDEX_SET[$target]:-}" ]]; then
            fail "cpeExtPsePortEntPhyIndex row '$row' points at entPhysicalIndex $target, which does not exist"
            dangling=$((dangling + 1))
        fi
    done
    if [[ "$dangling" -eq 0 ]]; then
        pass "all ${#PSE_PHY_ROWS[@]} cpeExtPsePortEntPhyIndex values resolve to a real entPhysicalIndex"
    fi
fi

echo "=== every entAliasMappingIdentifier target resolves to an existing ifIndex ==="
mapfile -t ALIAS_ROWS < <(walk_instance_value "$OID_ENT_ALIAS_MAPPING_IDENTIFIER")
if [[ "${#ALIAS_ROWS[@]}" -eq 0 ]]; then
    fail "entAliasMappingIdentifier returned no rows to check"
else
    dangling=0
    for row in "${ALIAS_ROWS[@]}"; do
        target="${row##* }"
        target="${target#.}"
        if [[ "$target" != "${OID_IF_INDEX}."* ]]; then
            fail "entAliasMappingIdentifier row '$row' does not point into ifIndex ($OID_IF_INDEX)"
            dangling=$((dangling + 1))
            continue
        fi
        candidate="${target#"${OID_IF_INDEX}."}"
        if [[ -z "${IF_INDEX_SET[$candidate]:-}" ]]; then
            fail "entAliasMappingIdentifier row '$row' points at ifIndex $candidate, which does not exist"
            dangling=$((dangling + 1))
        fi
    done
    if [[ "$dangling" -eq 0 ]]; then
        pass "all ${#ALIAS_ROWS[@]} entAliasMappingIdentifier targets resolve to a real ifIndex"
    fi
fi

echo "=== the two stack members have different cswSwitchRole values ==="
mapfile -t ROLE_ROWS < <(walk_instance_value "$OID_CSW_SWITCH_ROLE")
if [[ "${#ROLE_ROWS[@]}" -ne 2 ]]; then
    fail "cswSwitchRole returned ${#ROLE_ROWS[@]} row(s), expected exactly 2 stack members"
else
    ROLE1="${ROLE_ROWS[0]##* }"
    ROLE2="${ROLE_ROWS[1]##* }"
    if [[ "$ROLE1" != "$ROLE2" ]]; then
        pass "stack members have different roles ($ROLE1 vs $ROLE2)"
    else
        fail "both stack members report the same cswSwitchRole ($ROLE1)"
    fi
fi

echo "=== config-changed is later than config-saved ==="
CHANGED_RAW="$(snmpget "${SNMP_OPTS[@]}" "$AGENT" "$OID_CCM_RUNNING_LAST_CHANGED" 2>&1)"
SAVED_RAW="$(snmpget "${SNMP_OPTS[@]}" "$AGENT" "$OID_CCM_RUNNING_LAST_SAVED" 2>&1)"
CHANGED_TICKS="$(grep -oE '\([0-9]+\)' <<<"$CHANGED_RAW" | tr -d '()')"
SAVED_TICKS="$(grep -oE '\([0-9]+\)' <<<"$SAVED_RAW" | tr -d '()')"
if [[ -n "$CHANGED_TICKS" && -n "$SAVED_TICKS" && "$CHANGED_TICKS" -gt "$SAVED_TICKS" ]]; then
    pass "ccmHistoryRunningLastChanged ($CHANGED_TICKS) is later than ccmHistoryRunningLastSaved ($SAVED_TICKS)"
else
    fail "config-changed ($CHANGED_RAW) is not later than config-saved ($SAVED_RAW)"
fi

echo "=== PoE consumption never exceeds allocation, on any port ==="
declare -A PWR_ALLOCATED=()
while read -r idx value; do
    [[ -n "$idx" ]] && PWR_ALLOCATED["$idx"]="$value"
done < <(walk_instance_value "$OID_CPE_EXT_PSE_PORT_PWR_ALLOCATED")
declare -A PWR_CONSUMPTION=()
while read -r idx value; do
    [[ -n "$idx" ]] && PWR_CONSUMPTION["$idx"]="$value"
done < <(walk_instance_value "$OID_CPE_EXT_PSE_PORT_PWR_CONSUMPTION")
if [[ "${#PWR_ALLOCATED[@]}" -eq 0 ]]; then
    fail "cpeExtPsePortPwrAllocated returned no rows to check"
else
    over=0
    for idx in "${!PWR_ALLOCATED[@]}"; do
        allocated="${PWR_ALLOCATED[$idx]}"
        consumption="${PWR_CONSUMPTION[$idx]:-}"
        if [[ -z "$consumption" ]]; then
            fail "PoE port $idx has an allocation but no consumption reading"
            over=$((over + 1))
            continue
        fi
        if [[ "$consumption" -gt "$allocated" ]]; then
            fail "PoE port $idx consumes ${consumption}mW, over its ${allocated}mW allocation"
            over=$((over + 1))
        fi
    done
    if [[ "$over" -eq 0 ]]; then
        pass "PoE consumption stays within allocation on all ${#PWR_ALLOCATED[@]} ports"
    fi
fi

echo "=== lab down ==="
if ! "$LAB_SH" down; then
    fail "lab/lab.sh down did not succeed"
fi

echo "=== after down, the agent is actually gone (observed by walking it, not by the stop script's exit status) ==="
DOWN_PROBE="$(snmpget -v2c -c "$COMMUNITY" -t 1 -r 0 -Oqv "$AGENT" 1.3.6.1.2.1.1.1.0 2>&1)"
DOWN_PROBE_STATUS=$?
if [[ "$DOWN_PROBE_STATUS" -ne 0 && "$DOWN_PROBE" == *"Timeout"* ]]; then
    pass "no agent answers on $AGENT after down: $DOWN_PROBE"
else
    fail "an agent still answered on $AGENT after down: $DOWN_PROBE"
fi

if [[ "$FAILURES" -eq 0 ]]; then
    echo "test_lab.sh: all checks passed"
    exit 0
else
    echo "test_lab.sh: $FAILURES check(s) failed"
    exit 1
fi
