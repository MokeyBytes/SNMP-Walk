#!/usr/bin/env bash
# Exercises scripts/port-audit.sh and scripts/port-audit.py: one command,
# either language, produces a per-port table against the offline lab
# (docs/10-port-audit.md), and the two implementations agree byte for byte.
#
# This is also where the three index-mapping problems the slice exists to
# solve are proved against real data, not asserted in prose:
#
#   1. Bridge port -> ifIndex (dot1dTpFdbPort -> dot1dBasePortIfIndex).
#      The fixture offsets bridge ports from ifIndex by +100
#      (docs/08-the-offline-lab.md), so a script that assumes they are
#      equal attributes every learned MAC address to a port that does not
#      exist in this audit's own port list, and every macCount column
#      collapses to zero. Asserted below by name, not by grepping for a
#      token: ifIndex 1 must show a nonzero macCount.
#   2. LLDP local port number -> ifIndex. lldpLocPortNum is
#      not-accessible on this agent (decision 47): its value lives only in
#      the instance OID of lldpLocPortDesc / lldpRemTable, and on this
#      bridge it equals dot1dBasePort, not ifIndex, so it needs the same
#      +100 translation as #1. Asserted below: ifIndex 17
#      (TenGigabitEthernet1/1/1) must show its LLDP neighbour, reached
#      only by decoding instance OID 117 and translating it back to 17.
#   3. PoE (group, port) -> ifIndex, closed through
#      cpeExtPsePortEntPhyIndex (an entPhysicalIndex) and
#      entAliasMappingIdentifier (entPhysicalIndex -> ifIndex), never
#      assumed from the group/port numbers themselves. Asserted below:
#      ifIndex 1's poeDrawMw matches the fixture's own
#      cpeExtPsePortPwrConsumption.1.1 value, reached through that chain.
#
# Also exercises decision 16 (probe, never assume) against a MIB this
# agent genuinely does not implement (Q-BRIDGE-MIB), and decision 47
# directly: four objects (vlanTrunkPortIfIndex, cdpCacheIfIndex,
# cdpCacheDeviceIndex, lldpLocPortNum) must never be fetched as a column,
# only decoded from an instance OID; fetching one is a defect this test
# would not otherwise catch, so a mutation run breaking each mapping is
# part of this slice's own report rather than of this file (a mutation
# that makes the *code* fetch a not-accessible column errors out against a
# real agent in a way this offline fixture cannot reproduce either way).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BASH_AUDIT="$REPO_ROOT/scripts/port-audit.sh"
PY_AUDIT="$REPO_ROOT/scripts/port-audit.py"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="${LAB_PORT:-11161}"
AGENT="${LAB_HOST}:${LAB_PORT}"

FAILURES=0
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_port_audit.XXXXXX")"

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

lab_is_up=0
cleanup() {
    rm -rf "$WORK_DIR"
    if [[ "$lab_is_up" -eq 1 ]]; then
        "$LAB_SH" down >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

echo "=== both scripts exist ==="
if [[ -f "$BASH_AUDIT" ]]; then
    pass "$BASH_AUDIT exists"
else
    fail "$BASH_AUDIT does not exist"
fi
if [[ -f "$PY_AUDIT" ]]; then
    pass "$PY_AUDIT exists"
else
    fail "$PY_AUDIT does not exist"
fi
if [[ "$FAILURES" -gt 0 ]]; then
    echo "Stopping early: the scripts this test exercises do not exist yet." >&2
    exit 1
fi

echo "=== shellcheck is clean on scripts/port-audit.sh ==="
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck --shell=bash "$BASH_AUDIT"; then
        pass "shellcheck clean on scripts/port-audit.sh"
    else
        fail "shellcheck reported findings against scripts/port-audit.sh"
    fi
else
    fail "shellcheck is not on PATH; cannot verify the script is clean"
fi

echo "=== ruff is clean on scripts/port-audit.py ==="
if command -v ruff >/dev/null 2>&1; then
    if ruff check "$PY_AUDIT"; then
        pass "ruff clean on scripts/port-audit.py"
    else
        fail "ruff reported findings against scripts/port-audit.py"
    fi
else
    fail "ruff is not on PATH; cannot verify the script is clean"
fi

echo "=== every OID in this repository, including these new files, is cited ==="
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT"; then
    pass "citation check passed"
else
    fail "citation check failed"
fi

echo "=== starting the lab ==="
"$LAB_SH" down >/dev/null 2>&1 || true
if LAB_PORT="$LAB_PORT" "$LAB_SH" up; then
    lab_is_up=1
    pass "lab is up on $AGENT"
else
    fail "lab/lab.sh up did not succeed"
    exit 1
fi

CREDS="$WORK_DIR/creds.env"
cat > "$CREDS" <<'EOF'
SNMP_VERSION=2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$CREDS"

BASH_OUT="$WORK_DIR/bash.tsv"
PY_OUT="$WORK_DIR/py.tsv"

echo "=== scripts/port-audit.sh runs cleanly against the lab ==="
if "$BASH_AUDIT" "$CREDS" "$AGENT" > "$BASH_OUT" 2>"$WORK_DIR/bash.err"; then
    pass "port-audit.sh exited 0"
else
    fail "port-audit.sh exited nonzero: $(cat "$WORK_DIR/bash.err")"
fi

echo "=== scripts/port-audit.py runs cleanly against the lab ==="
if python3 "$PY_AUDIT" "$CREDS" "$AGENT" > "$PY_OUT" 2>"$WORK_DIR/py.err"; then
    pass "port-audit.py exited 0"
else
    fail "port-audit.py exited nonzero: $(cat "$WORK_DIR/py.err")"
fi

echo "=== the two implementations produce byte-identical output ==="
if diff -u "$BASH_OUT" "$PY_OUT" > "$WORK_DIR/diff.txt"; then
    pass "scripts/port-audit.sh and scripts/port-audit.py agree byte for byte"
else
    fail "outputs differ: $(cat "$WORK_DIR/diff.txt")"
fi

echo "=== the table covers exactly the 21 switchports (excludes the SVI, ifIndex 22) ==="
row_count="$(($(wc -l < "$BASH_OUT") - 1))"
if [[ "$row_count" -eq 21 ]]; then
    pass "21 data rows (16 access + 4 uplinks + 1 port-channel)"
else
    fail "expected 21 data rows, got $row_count"
fi
if grep -qE '^22[[:space:]]' "$BASH_OUT"; then
    fail "ifIndex 22 (Vlan1, an SVI, not a switchport) appears in the table"
else
    pass "ifIndex 22 (Vlan1) correctly excluded"
fi

echo "=== mapping 1: bridge port -> ifIndex, proved via the MAC-count column ==="
# dot1dTpFdbPort.<mac-of-a-station-on-bridge-port-101> = 101, which
# dot1dBasePortIfIndex.101 translates to ifIndex 1. A script that skipped
# the translation (or assumed bridge port == ifIndex) would attribute this
# entry to a port that does not appear in a 21-port table, and ifIndex 1's
# own macCount would read zero.
ifindex1_row="$(awk -F'\t' '$1 == "1"' "$BASH_OUT")"
mac_count="$(printf '%s' "$ifindex1_row" | awk -F'\t' '{print $15}')"
if [[ "$mac_count" -ge 1 ]] 2>/dev/null; then
    pass "ifIndex 1 shows a nonzero macCount ($mac_count), proving dot1dTpFdbPort was translated through dot1dBasePortIfIndex rather than assumed equal to ifIndex"
else
    fail "ifIndex 1's macCount was '$mac_count', expected >= 1: the bridge-port-to-ifIndex translation did not run, or ran wrong"
fi

echo "=== mapping 2: LLDP local port number -> ifIndex, proved via the neighbour column ==="
# lldpLocPortNum is not-accessible on this agent (decision 47); the local
# port number lives only in lldpRemTable's own instance OID
# (lldpRemTimeMark.lldpRemLocalPortNum.lldpRemIndex = 0.117.1), and 117 is
# a bridge port, not ifIndex 117 (which does not exist in a 21-port
# table). Only decoding the instance and translating 117 -> ifIndex 17
# via dot1dBasePortIfIndex recovers the right row.
ifindex17_row="$(awk -F'\t' '$1 == "17"' "$BASH_OUT")"
neighbor="$(printf '%s' "$ifindex17_row" | awk -F'\t' '{print $10}')"
neighbor_source="$(printf '%s' "$ifindex17_row" | awk -F'\t' '{print $12}')"
if [[ "$neighbor" == "core-sw1.example.invalid" ]]; then
    pass "ifIndex 17 (Te1/1/1) shows LLDP neighbour core-sw1.example.invalid, proving lldpRemLocalPortNum 117 was decoded from the instance OID and translated via dot1dBasePortIfIndex"
else
    fail "ifIndex 17's neighbour was '$neighbor', expected core-sw1.example.invalid"
fi
# ifIndex 17 also has a CDP entry naming the same neighbour (CISCO-CDP-MIB
# is indexed directly by ifIndex, no bridge-port translation involved), so
# the assertion above alone cannot tell a working LLDP translation from a
# broken one silently falling back to CDP. neighborSource closes that gap.
if [[ "$neighbor_source" == "lldp" ]]; then
    pass "ifIndex 17's neighbourSource is 'lldp', confirming the LLDP mapping itself answered rather than the CDP fallback masking a broken one"
else
    fail "ifIndex 17's neighborSource was '$neighbor_source', expected 'lldp'"
fi

echo "=== mapping 3: PoE (group,port) -> ifIndex, proved via the PoE columns closing through ENTITY-MIB ==="
# cpeExtPsePortEntPhyIndex.1.1 = 1101 (an entPhysicalIndex, not an
# ifIndex); entAliasMappingIdentifier.1101.0 points at
# ifIndex.1 (1.3.6.1.2.1.2.2.1.1.1). Only walking that whole chain
# recovers that group 1 port 1's power draw belongs to ifIndex 1.
poe_draw="$(printf '%s' "$ifindex1_row" | awk -F'\t' '{print $14}')"
if [[ "$poe_draw" == "8200" ]]; then
    pass "ifIndex 1 shows poeDrawMw 8200, matching cpeExtPsePortPwrConsumption.1.1 reached through cpeExtPsePortEntPhyIndex and entAliasMappingIdentifier"
else
    fail "ifIndex 1's poeDrawMw was '$poe_draw', expected 8200 (cpeExtPsePortPwrConsumption.1.1)"
fi

echo "=== decision 47: none of the four withheld not-accessible columns is ever fetched as a value ==="
# The mechanism, not the token: neither script may contain the *numeric*
# OID of vlanTrunkPortIfIndex, cdpCacheIfIndex, cdpCacheDeviceIndex, or
# lldpLocPortNum, which is what a GET or a walk actually needs to fetch
# one. Both scripts' prose comments name these objects by their mnemonic
# name to explain why they are avoided, so checking for the name itself
# would flag that correct, necessary prose; checking for the numeric OID
# instead flags only an actual fetch attempt.
WITHHELD_OIDS=(
    "1.3.6.1.4.1.9.9.46.1.6.1.1.1"    # vlanTrunkPortIfIndex
    "1.3.6.1.4.1.9.9.23.1.2.1.1.1"    # cdpCacheIfIndex
    "1.3.6.1.4.1.9.9.23.1.2.1.1.2"    # cdpCacheDeviceIndex
    "1.0.8802.1.1.2.1.3.7.1.1"        # lldpLocPortNum
)
withheld_found=0
for oid in "${WITHHELD_OIDS[@]}"; do
    # Anchored with a trailing quote, not a bare substring match: several
    # of these are numeric prefixes of OIDs the scripts legitimately do
    # use (vlanTrunkPortIfIndex's OID, ...46.1.6.1.1.1, is itself a
    # substring of vlanTrunkPortDynamicStatus's, ...46.1.6.1.1.14), so an
    # unanchored grep would flag a correct citation as a violation.
    escaped_oid="${oid//./\\.}"
    if grep -qE "\"${escaped_oid}\"" "$BASH_AUDIT" "$PY_AUDIT"; then
        fail "found the not-accessible OID $oid (decision 47) in a script; it must be decoded from an instance suffix, never fetched"
        withheld_found=1
    fi
done
if [[ "$withheld_found" -eq 0 ]]; then
    pass "neither script's numeric OIDs include vlanTrunkPortIfIndex, cdpCacheIfIndex, cdpCacheDeviceIndex, or lldpLocPortNum"
fi

echo "=== trunk role, decoded from the instance OID of a not-accessible index (decision 47) ==="
# vlanTrunkPortIfIndex is not-accessible; this table is indexed directly
# by ifIndex (unlike the bridge/LLDP port tables), so ifIndex 17 must show
# up as trunking with native VLAN 99, decoded from
# vlanTrunkPortNativeVlan.17 and vlanTrunkPortDynamicStatus.17's own
# instance suffixes, never from a vlanTrunkPortIfIndex GET.
vlan_role="$(printf '%s' "$ifindex17_row" | awk -F'\t' '{print $8}')"
vlan_id="$(printf '%s' "$ifindex17_row" | awk -F'\t' '{print $9}')"
if [[ "$vlan_role" == "trunk" && "$vlan_id" == "99" ]]; then
    pass "ifIndex 17 shows trunk role with native VLAN 99"
else
    fail "ifIndex 17's vlan role/id was '$vlan_role'/'$vlan_id', expected trunk/99"
fi

echo "=== an access port shows its access VLAN ==="
ifindex1_vlan_role="$(printf '%s' "$ifindex1_row" | awk -F'\t' '{print $8}')"
ifindex1_vlan_id="$(printf '%s' "$ifindex1_row" | awk -F'\t' '{print $9}')"
if [[ "$ifindex1_vlan_role" == "access" && "$ifindex1_vlan_id" == "10" ]]; then
    pass "ifIndex 1 shows access role with VLAN 10"
else
    fail "ifIndex 1's vlan role/id was '$ifindex1_vlan_role'/'$ifindex1_vlan_id', expected access/10"
fi

echo "=== the duplex mismatch the fixture plants on Gi1/0/3 (ifIndex 3) is visible ==="
ifindex3_row="$(awk -F'\t' '$1 == "3"' "$BASH_OUT")"
duplex3="$(printf '%s' "$ifindex3_row" | awk -F'\t' '{print $7}')"
in_errors3="$(printf '%s' "$ifindex3_row" | awk -F'\t' '{print $16}')"
if [[ "$duplex3" == "halfDuplex" && "$in_errors3" -gt 0 ]] 2>/dev/null; then
    pass "ifIndex 3 shows halfDuplex with nonzero inErrors, the planted mismatch signature"
else
    fail "ifIndex 3's duplex/inErrors was '$duplex3'/'$in_errors3', expected halfDuplex/>0"
fi

echo "=== a MIB this agent genuinely does not implement (Q-BRIDGE-MIB) is reported unsupported, not blank (decision 16) ==="
if grep -q "Q-BRIDGE-MIB: unsupported" "$WORK_DIR/bash.err"; then
    pass "port-audit.sh reports Q-BRIDGE-MIB unsupported on stderr"
else
    fail "port-audit.sh did not report Q-BRIDGE-MIB as unsupported: $(cat "$WORK_DIR/bash.err")"
fi
if grep -q "Q-BRIDGE-MIB: unsupported" "$WORK_DIR/py.err"; then
    pass "port-audit.py reports Q-BRIDGE-MIB unsupported on stderr"
else
    fail "port-audit.py did not report Q-BRIDGE-MIB as unsupported: $(cat "$WORK_DIR/py.err")"
fi

echo "=== stopping the lab ==="
if "$LAB_SH" down; then
    lab_is_up=0
    pass "lab/lab.sh down succeeded"
else
    fail "lab/lab.sh down did not succeed"
fi
if LAB_PORT="$LAB_PORT" "$LAB_SH" status 2>&1 | grep -q "not running"; then
    pass "the agent is confirmed stopped (observed, not just the exit status of down)"
else
    fail "lab/lab.sh status did not confirm the agent stopped"
fi

echo
if [[ "$FAILURES" -eq 0 ]]; then
    echo "All checks passed."
    exit 0
else
    echo "$FAILURES check(s) failed."
    exit 1
fi
