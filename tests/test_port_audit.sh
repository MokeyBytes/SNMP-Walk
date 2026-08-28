#!/usr/bin/env bash
# Exercises scripts/port-audit.sh and scripts/port-audit.py: one command,
# either language, produces a per-port table against the offline lab
# (docs/10-port-audit.md).
#
# The seam the plan named for both implementations is a checked-in
# expected report (decision 70): tests/port_audit_expected.tsv. Each
# script's real output is diffed against that file directly, not only
# against the other script's output. Two implementations diffed only
# against each other catch how they differ, never how they agree while
# both being wrong: a round-1 review applied seven mutations to both
# implementations identically (blanking columns, printing raw integers
# instead of enum labels, deleting the CDP path entirely) and the
# cross-language diff caught none of them, because both sides were
# mutated the same way. The golden-file diff catches all of those; the
# cross-language diff stays as a second check, for the ways the two
# implementations could still differ from each other without either
# matching the golden file (which would mean the golden file itself needs
# regenerating, not that either script is wrong).
#
# Two of the seven round-1 mutations remain live against this fixture and
# are not this test's job to close (decision 73): replacing the bridge-
# port map with `bridge_port - 100` arithmetic, and composing the PoE
# ifIndex as `(group - 1) * 8 + port` arithmetic. This fixture's bridge-
# port offset is uniform and its PoE groups are equal-sized, so both
# formulas reproduce the right table exactly; no assertion on this data
# can tell that lookup from the coincidence. The fixture is hardened
# elsewhere, and tests/port_audit_expected.tsv is regenerated once it is.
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
# agent genuinely does not implement (Q-BRIDGE-MIB), decision 72 (a
# neighbour-cache probe reporting its honest third outcome rather than a
# confident "no"), and decision 47 directly: four objects
# (vlanTrunkPortIfIndex, cdpCacheIfIndex, cdpCacheDeviceIndex,
# lldpLocPortNum) must never be fetched as a column, only decoded from an
# instance OID; fetching one is a defect this test would not otherwise
# catch, so a mutation run breaking each mapping is part of this slice's
# own report rather than of this file (a mutation that makes the *code*
# fetch a not-accessible column errors out against a real agent in a way
# this offline fixture cannot reproduce either way).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BASH_AUDIT="$REPO_ROOT/scripts/port-audit.sh"
PY_AUDIT="$REPO_ROOT/scripts/port-audit.py"
EXPECTED_FILE="$REPO_ROOT/tests/port_audit_expected.tsv"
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
# shellcheck disable=SC2329  # invoked indirectly, by the trap right below it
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
if [[ -f "$EXPECTED_FILE" ]]; then
    pass "$EXPECTED_FILE exists"
else
    fail "$EXPECTED_FILE does not exist"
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

# ---------------------------------------------------------------------------
# decision 80 + P1: one calling convention, CREDENTIALS_FILE AGENT, across
# every entry point in the repository -- discovered, not hand-enumerated.
# Before this slice's review round, "every" here was four hand-written
# lines plus a glob naming two use-cases/ subdirectories, so a fifth
# scripts/ tool, a seventh recipe, or a third use-cases/ subdirectory
# would all have been silently unchecked, and the transposition half was
# asserted against scripts/port-audit.sh alone, leaving five of the rule's
# six copies (decision 91) with no test at all. Both loops below instead
# discover their targets: scripts/ is globbed rather than listed (its
# sourced-not-run library files start with "_" and are skipped), and
# use-cases/ subdirectories are discovered rather than named, so a new
# scripts/ tool, a new recipe, or a new subdirectory all join both checks
# automatically.
#
# 28 entry points today, under CONTEXT.md's own definition of an entry
# point (one script a reader runs directly): four in scripts/ -- two
# tools, port-audit and inventory-audit, each shipped once per language --
# plus twelve recipe pairs (24 files) split across use-cases/interfaces
# and use-cases/system.
# ---------------------------------------------------------------------------

# _discover_entry_points: prints one "LABEL<FS>KIND<FS>PATH" line per entry
# point this repository ships, KIND being "sh" or "py". <FS> is a form
# feed: neither a label nor a path this repository produces contains one,
# unlike a space or a colon.
_discover_entry_points() {
    local f base uc_dir uc_subdir
    for f in "$REPO_ROOT"/scripts/*.sh; do
        base="$(basename "$f")"
        [[ "$base" == _* ]] && continue
        printf 'scripts/%s\fsh\f%s\n' "$base" "$f"
    done
    for f in "$REPO_ROOT"/scripts/*.py; do
        base="$(basename "$f")"
        [[ "$base" == _* ]] && continue
        printf 'scripts/%s\fpy\f%s\n' "$base" "$f"
    done
    for uc_dir in "$REPO_ROOT"/use-cases/*/; do
        uc_subdir="$(basename "$uc_dir")"
        for f in "$uc_dir"[0-9][0-9]-*.sh; do
            [[ -f "$f" ]] || continue
            printf 'use-cases/%s/%s\fsh\f%s\n' "$uc_subdir" "$(basename "$f")" "$f"
        done
        for f in "$uc_dir"[0-9][0-9]-*.py; do
            [[ -f "$f" ]] || continue
            printf 'use-cases/%s/%s\fpy\f%s\n' "$uc_subdir" "$(basename "$f")" "$f"
        done
    done
}

_entry_point_check() {
    local desc="$1"
    shift
    local err="$WORK_DIR/entrypoint.err"
    if "$@" >/dev/null 2>"$err"; then
        pass "$desc accepts 'CREDENTIALS_FILE AGENT'"
    else
        fail "$desc rejected 'CREDENTIALS_FILE AGENT' (exit $?): $(cat "$err")"
    fi
}

echo "=== decision 80: every entry point accepts the same CREDENTIALS_FILE AGENT argument vector ==="
entry_point_count=0
while IFS=$'\f' read -r label kind path; do
    entry_point_count=$((entry_point_count + 1))
    if [[ "$kind" == "sh" ]]; then
        _entry_point_check "$label" "$path" "$CREDS" "$AGENT"
    else
        _entry_point_check "$label" python3 "$path" "$CREDS" "$AGENT" --backend subprocess
    fi
done < <(_discover_entry_points)

if [[ "$entry_point_count" -eq 28 ]]; then
    pass "discovered 28 entry points (4 scripts/ files, 2 tools; 24 use-cases/ recipe files, 12 pairs)"
else
    fail "discovered $entry_point_count entry points, expected 28 -- the glob above found more or fewer than CONTEXT.md's definition predicts"
fi

echo "=== decision 91: every entry point rejects a transposed vector with the same exit code, naming the transposition ==="
# The malformed/transposed case decision 80 requires, looped over every
# discovered entry point rather than scripts/port-audit.sh alone (P1): an
# agent string passed where CREDENTIALS_FILE belongs must be refused as a
# transposition, not reported as a missing credentials file, and (decision
# 91) every one of them must now agree on the exit code, 2.
TRANSPOSED_EXIT_CODE=2
while IFS=$'\f' read -r label kind path; do
    TRANSPOSED_ERR="$WORK_DIR/transposed.err"
    if [[ "$kind" == "sh" ]]; then
        "$path" "$AGENT" "$CREDS" >/dev/null 2>"$TRANSPOSED_ERR"
    else
        python3 "$path" "$AGENT" "$CREDS" --backend subprocess >/dev/null 2>"$TRANSPOSED_ERR"
    fi
    transposed_status=$?
    if [[ "$transposed_status" -eq 0 ]]; then
        fail "$label accepted a transposed 'AGENT CREDENTIALS_FILE' vector instead of rejecting it"
    elif ! grep -q "transposed" "$TRANSPOSED_ERR"; then
        fail "$label rejected the transposed vector but did not name it as a transposition: $(cat "$TRANSPOSED_ERR")"
    elif grep -q "credentials file not found" "$TRANSPOSED_ERR"; then
        fail "$label blamed a transposed AGENT argument on a missing credentials file, rather than naming the transposition"
    elif [[ "$transposed_status" -ne "$TRANSPOSED_EXIT_CODE" ]]; then
        fail "$label exited $transposed_status on a transposed vector, expected $TRANSPOSED_EXIT_CODE (decision 91: one exit convention)"
    else
        pass "$label rejects a transposed argument vector, naming it and exiting $TRANSPOSED_EXIT_CODE"
    fi
done < <(_discover_entry_points)

echo "=== decision 91: a bare hostname AGENT (no ':port') is accepted, not rejected as transposed ==="
# S4: the second, now-removed rule declared an AGENT transposed when it
# was not host:port-shaped AND named a file that exists on disk. A bare
# hostname is a legal AGENT (net-snmp defaults to port 161), so a
# CREDENTIALS_FILE/AGENT pair where a file happens to share AGENT's name
# is a real, working invocation, not a transposition. Checked directly
# against the shared shell and Python homes, not an entry point, because
# an entry point would also need a real bare-hostname agent it could
# actually reach to prove the rest of the run continues.
BARE_HOSTNAME_DIR="$WORK_DIR/bare-hostname-check"
mkdir -p "$BARE_HOSTNAME_DIR"
BARE_HOSTNAME="core-sw1"
touch "$BARE_HOSTNAME_DIR/$BARE_HOSTNAME"
if (
    cd "$BARE_HOSTNAME_DIR" || exit 1
    # shellcheck source=/dev/null
    source "$REPO_ROOT/lib/snmp_common.sh"
    snmp_check_arg_order "$CREDS" "$BARE_HOSTNAME" "test"
); then
    pass "snmp_check_arg_order accepts a bare hostname AGENT even when a same-named file exists in the working directory"
else
    fail "snmp_check_arg_order rejected a bare hostname AGENT as transposed, merely because a same-named file exists"
fi
if python3 -c "
import sys
sys.path.insert(0, '$REPO_ROOT')
sys.path.insert(0, '$BARE_HOSTNAME_DIR')
import os
os.chdir('$BARE_HOSTNAME_DIR')
from lib.snmpaudit.argcheck import check_arg_order
check_arg_order('$CREDS', '$BARE_HOSTNAME', 'test')
"; then
    pass "lib.snmpaudit.argcheck.check_arg_order accepts a bare hostname AGENT even when a same-named file exists"
else
    fail "lib.snmpaudit.argcheck.check_arg_order rejected a bare hostname AGENT as transposed, merely because a same-named file exists"
fi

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

echo "=== scripts/port-audit.sh matches the committed expected report ==="
# The seam (decision 70): each implementation is checked against a golden
# file first, not only against each other. This is what catches a
# mutation applied identically to both scripts, which the cross-language
# diff below cannot.
if diff -u "$EXPECTED_FILE" "$BASH_OUT" > "$WORK_DIR/bash_expected_diff.txt"; then
    pass "scripts/port-audit.sh matches tests/port_audit_expected.tsv"
else
    fail "scripts/port-audit.sh differs from the expected report: $(cat "$WORK_DIR/bash_expected_diff.txt")"
fi

echo "=== scripts/port-audit.py matches the committed expected report ==="
if diff -u "$EXPECTED_FILE" "$PY_OUT" > "$WORK_DIR/py_expected_diff.txt"; then
    pass "scripts/port-audit.py matches tests/port_audit_expected.tsv"
else
    fail "scripts/port-audit.py differs from the expected report: $(cat "$WORK_DIR/py_expected_diff.txt")"
fi

echo "=== the two implementations also produce byte-identical output ==="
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
#
# Comments are stripped first (neither script has a '#' inside a string
# literal, so a naive 's/#.*//' is exact here), then each candidate OID is
# matched as a token: not preceded or followed by a digit or a dot, so it
# can be a substring of a longer cited OID (vlanTrunkPortIfIndex's OID,
# ...46.1.6.1.1.1, is itself a numeric prefix of
# vlanTrunkPortDynamicStatus's, ...46.1.6.1.1.14) without matching one,
# and it does not depend on the OID being quoted. The round-1 version of
# this check anchored on a trailing quote instead, which an unquoted OID
# assignment defeated outright; this one does not care whether the OID is
# quoted, assigned bare, or embedded in an expression.
WITHHELD_OIDS=(
    "1.3.6.1.4.1.9.9.46.1.6.1.1.1"    # vlanTrunkPortIfIndex
    "1.3.6.1.4.1.9.9.23.1.2.1.1.1"    # cdpCacheIfIndex
    "1.3.6.1.4.1.9.9.23.1.2.1.1.2"    # cdpCacheDeviceIndex
    "1.0.8802.1.1.2.1.3.7.1.1"        # lldpLocPortNum
)
withheld_found=0
for script in "$BASH_AUDIT" "$PY_AUDIT"; do
    stripped="$(sed 's/#.*//' "$script")"
    for oid in "${WITHHELD_OIDS[@]}"; do
        escaped_oid="${oid//./\\.}"
        pattern="(^|[^0-9.])${escaped_oid}([^0-9.]|\$)"
        if printf '%s\n' "$stripped" | grep -qE "$pattern"; then
            fail "found the not-accessible OID $oid (decision 47) as a token in $(basename "$script"); it must be decoded from an instance suffix, never fetched"
            withheld_found=1
        fi
    done
done
if [[ "$withheld_found" -eq 0 ]]; then
    pass "neither script's code (comments stripped) contains vlanTrunkPortIfIndex, cdpCacheIfIndex, cdpCacheDeviceIndex, or lldpLocPortNum as a token"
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

echo "=== the multi-neighbour rule: the last matching row wins, in both languages ==="
# Not lab-dependent: the fixture has no port with two neighbours on it
# (decision 73 defers hardening the fixture to have one). Proved directly
# against each language's real function instead of a reimplementation of
# it: for bash, _pa_lookup is extracted out of the actual script and
# sourced; for Python, port-audit.py is imported as a module and
# lldp_neighbors_by_ifindex is called against a fake backend (the one
# seam this test needs to control).
LOOKUP_FN_FILE="$WORK_DIR/pa_lookup_fn.sh"
awk '/^_pa_lookup\(\) \{/,/^}/' "$BASH_AUDIT" > "$LOOKUP_FN_FILE"
if [[ -s "$LOOKUP_FN_FILE" ]]; then
    MULTI_FILE="$WORK_DIR/multi_neighbor.tsv"
    printf '17\tfirst-neighbour\n17\tsecond-neighbour\n' > "$MULTI_FILE"
    multi_result="$(
        ABSENT="-"
        # shellcheck disable=SC1090
        source "$LOOKUP_FN_FILE"
        _pa_lookup "$MULTI_FILE" 17
    )"
    if [[ "$multi_result" == "second-neighbour" ]]; then
        pass "scripts/port-audit.sh's _pa_lookup returns the last matching row for a duplicate key"
    else
        fail "_pa_lookup returned '$multi_result' for a duplicate key, expected 'second-neighbour' (the last row)"
    fi
else
    fail "could not extract _pa_lookup out of $BASH_AUDIT to test it"
fi

if python3 - "$PY_AUDIT" <<'PYEOF'
import importlib.util
import sys

path = sys.argv[1]
spec = importlib.util.spec_from_file_location("port_audit_under_test", path)
port_audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(port_audit)


class FakeRow:
    def __init__(self, oid, value):
        self.oid = oid
        self.value = value


class FakeBackend:
    def __init__(self, rows_by_oid):
        self._rows_by_oid = rows_by_oid

    def walk(self, base_oid):
        return self._rows_by_oid.get(base_oid, [])


sysname_base = port_audit.LLDP_REM_SYS_NAME
portid_base = port_audit.LLDP_REM_PORT_ID
rows = [
    FakeRow(f"{sysname_base}.0.117.1", "first-neighbour"),
    FakeRow(f"{sysname_base}.0.117.2", "second-neighbour"),
]
backend = FakeBackend({sysname_base: rows, portid_base: []})
bridge_port_to_ifindex = {"117": "17"}
result = port_audit.lldp_neighbors_by_ifindex(backend, bridge_port_to_ifindex)
name, _port = result["17"]
assert name == "second-neighbour", f"expected 'second-neighbour', got {name!r}"
PYEOF
then
    pass "scripts/port-audit.py's lldp_neighbors_by_ifindex keeps the last-walked row for a duplicate ifIndex"
else
    fail "scripts/port-audit.py's lldp_neighbors_by_ifindex did not keep the last-walked row for a duplicate ifIndex"
fi

echo "=== macCount is '-', not '0', for a switch where BRIDGE-MIB itself is unsupported ==="
# Also not lab-dependent: this fixture always implements BRIDGE-MIB, so
# the unsupported branch is proved directly against the real
# _pa_lookup/_pa_supported/_pa_mac_count trio, sourced out of the script,
# against a synthetic MIB_SUPPORT_FILE that says BRIDGE-MIB is
# unsupported.
MACCOUNT_FN_FILE="$WORK_DIR/pa_maccount_fn.sh"
{
    awk '/^_pa_lookup\(\) \{/,/^}/' "$BASH_AUDIT"
    awk '/^_pa_supported\(\) \{/,/^}/' "$BASH_AUDIT"
    awk '/^_pa_mac_count\(\) \{/,/^}/' "$BASH_AUDIT"
} > "$MACCOUNT_FN_FILE"
SYNTH_MIB_SUPPORT="$WORK_DIR/synth_mib_support.tsv"
SYNTH_MAC_COUNTS="$WORK_DIR/synth_mac_counts.tsv"
printf 'BRIDGE-MIB\tunsupported\n' > "$SYNTH_MIB_SUPPORT"
printf '1\t7\n' > "$SYNTH_MAC_COUNTS"
maccount_result="$(
    ABSENT="-"
    MIB_SUPPORT_FILE="$SYNTH_MIB_SUPPORT"
    MAC_COUNTS_FILE="$SYNTH_MAC_COUNTS"
    # shellcheck disable=SC1090
    source "$MACCOUNT_FN_FILE"
    _pa_mac_count 1
)"
if [[ "$maccount_result" == "-" ]]; then
    pass "_pa_mac_count prints '-' when BRIDGE-MIB is unsupported, even though this ifIndex has a stale count on file"
else
    fail "_pa_mac_count returned '$maccount_result' with BRIDGE-MIB unsupported, expected '-'"
fi
printf 'BRIDGE-MIB\tsupported\n' > "$SYNTH_MIB_SUPPORT"
# The three assignments below are read only by the functions the source
# on the next line brings in, which is why shellcheck can't see the use
# (the same shape two lines up gets a pass; it isn't the final assignment
# to these names in the file, this one is).
# shellcheck disable=SC2034
maccount_result="$(
    ABSENT="-"
    MIB_SUPPORT_FILE="$SYNTH_MIB_SUPPORT"
    MAC_COUNTS_FILE="$SYNTH_MAC_COUNTS"
    # shellcheck disable=SC1090
    source "$MACCOUNT_FN_FILE"
    _pa_mac_count 1
)"
if [[ "$maccount_result" == "7" ]]; then
    pass "_pa_mac_count prints the real count when BRIDGE-MIB is supported"
else
    fail "_pa_mac_count returned '$maccount_result' with BRIDGE-MIB supported, expected '7'"
fi

echo "=== a cache-shaped probe reports 'indeterminate', not 'unsupported', for a table this agent has nothing in (decision 72) ==="
# Not exercised any other way in this file: this fixture's own CDP table
# does have rows, so CISCO-CDP-MIB always probes 'supported' end to end.
# Q-BRIDGE-MIB's dot1qVlanStaticName is the one object this lab genuinely
# never answers (decision 16's own unsupported case, above), which makes
# it a real stand-in for "this agent has nothing here": run through the
# real _pa_probe/probe_cache_table, marked as a cache-shaped probe, the
# outcome must be 'indeterminate', not a confident 'unsupported'.
PROBE_FN_FILE="$WORK_DIR/pa_probe_fn.sh"
awk '/^_pa_probe\(\) \{/,/^}/' "$BASH_AUDIT" > "$PROBE_FN_FILE"
SYNTH_PROBE_MIB_SUPPORT="$WORK_DIR/synth_probe_mib_support.tsv"
: > "$SYNTH_PROBE_MIB_SUPPORT"
probe_result="$(
    # A command-substitution subshell inherits this script's own EXIT/INT/
    # TERM trap dispositions (its "cleanup", which stops the lab). Without
    # clearing them first, snmp_build_args below chains its own credentials-
    # cleanup onto that inherited trap (exactly as decision 66 asks a real
    # consumer script to), and this subshell's own exit then fires
    # "cleanup" early, stopping the lab mid-test. Cleared here because this
    # subshell is a throwaway harness, not the script snmp_common.sh
    # actually expects to own the process's exit.
    trap - EXIT INT TERM
    # shellcheck source=/dev/null
    source "$REPO_ROOT/lib/snmp_common.sh"
    snmp_load_credentials "$CREDS" >/dev/null
    snmp_build_args >/dev/null
    # Read only by _pa_probe, brought in by the source on the next line.
    # shellcheck disable=SC2034
    MIB_SUPPORT_FILE="$SYNTH_PROBE_MIB_SUPPORT"
    # shellcheck disable=SC1090
    source "$PROBE_FN_FILE"
    _pa_probe "SOME-CACHE-MIB" "1.3.6.1.2.1.17.7.1.4.3.1.1" cache >/dev/null
    awk -F'\t' '$1=="SOME-CACHE-MIB" {print $2}' "$SYNTH_PROBE_MIB_SUPPORT"
)"
if [[ "$probe_result" == "indeterminate" ]]; then
    pass "scripts/port-audit.sh's _pa_probe reports 'indeterminate' for a cache-shaped probe of a genuinely empty table"
else
    fail "_pa_probe (cache kind) on an empty table returned '$probe_result', expected 'indeterminate'"
fi

if python3 - "$PY_AUDIT" "$LAB_HOST" "$LAB_PORT" <<'PYEOF'
import importlib.util
import sys

path, host, port = sys.argv[1:]
spec = importlib.util.spec_from_file_location("port_audit_under_test", path)
port_audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(port_audit)

from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit.credentials import Credentials

creds = Credentials(version="v2c", community="public")
backend = SubprocessBackend(host, int(port), creds)
result = port_audit.probe_cache_table(backend, port_audit.DOT1Q_VLAN_STATIC_NAME)
assert result == port_audit.MibProbeResult.INDETERMINATE, f"expected INDETERMINATE, got {result!r}"
PYEOF
then
    pass "scripts/port-audit.py's probe_cache_table reports INDETERMINATE for a cache-shaped probe of a genuinely empty table"
else
    fail "scripts/port-audit.py's probe_cache_table did not report INDETERMINATE for an empty cache-shaped table"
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
