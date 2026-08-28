#!/usr/bin/env bash
# Port audit: one row per switchport, against a Catalyst 9300.
#
#   scripts/port-audit.sh CREDENTIALS_FILE AGENT
#
# CREDENTIALS_FILE is lib/snmp_common.sh's own KEY=VALUE format (see
# lib/snmp_credentials.example); AGENT is host:port, for example
# 127.0.0.1:11161 for the offline lab. Prints a tab-separated table to
# stdout, one header row and one row per switchport (every interface
# whose ifType is ethernetCsmacd or ieee8023adLag; an SVI such as Vlan1
# is not a switchport and is left out). MIB-support probe results go to
# stderr, not stdout, so stdout stays a clean table.
#
# scripts/port-audit.py is the same audit in Python; the two are proved
# to produce byte-identical output against the lab in
# tests/test_port_audit.sh, and docs/10-port-audit.md explains the design
# in prose, including why this file resolves three index mappings
# explicitly and separately rather than assuming any of them equals
# ifIndex, and decision 47 on the four objects it must never fetch as a
# column because their own MIBs declare them not-accessible. Every walk
# this file does goes through lib/snmp_common.sh's snmp_walk (decision
# 71), which normalises a -Oqnet row the same way
# lib/snmpaudit/backends/subprocess_backend.py's SubprocessBackend
# normalises the same request, so the claim that the two languages agree
# is true by construction rather than by inspection.
#
# Targets bash 3.2 as well as bash 4+ (no associative arrays): every
# per-port mapping this script builds (bridge port -> ifIndex, MAC counts,
# LLDP/CDP neighbours, VLAN role, PoE) is a small tab-separated file under
# a private work directory instead, looked up with awk. Every table this
# audit reads tops out at 22 rows, so an O(n) awk lookup per query costs
# nothing that matters.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB_FILE="$REPO_ROOT/lib/snmp_common.sh"
ENUMS_CSV="$REPO_ROOT/reference/enums.csv"

# shellcheck source=/dev/null
source "$LIB_FILE"

usage() {
    echo "usage: $(basename "$0") CREDENTIALS_FILE AGENT" >&2
    echo "  CREDENTIALS_FILE: a KEY=VALUE file, see lib/snmp_credentials.example" >&2
    echo "  AGENT: host:port, e.g. 127.0.0.1:11161" >&2
}

# 2 is this repository's one exit code for a usage error (decision 91),
# including a transposed argument order below.
if [[ $# -ne 2 ]]; then
    usage
    exit 2
fi

CREDENTIALS_FILE="$1"
AGENT="$2"
if ! snmp_check_arg_order "$CREDENTIALS_FILE" "$AGENT" "$(basename "$0")"; then
    exit 2
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/port-audit.XXXXXX")"
cleanup() {
    rm -rf "$WORK_DIR"
    snmp_cleanup_credentials
}
trap cleanup EXIT

if ! snmp_load_credentials "$CREDENTIALS_FILE"; then
    exit 1
fi
if ! snmp_build_args; then
    exit 1
fi

ABSENT="-"

# ---------------------------------------------------------------------------
# Every numeric OID below is a row in reference/oids.csv; this file
# introduces none of its own (the citation checker enforces that against
# this file too).
# ---------------------------------------------------------------------------

OID_IF_TYPE="1.3.6.1.2.1.2.2.1.3"
OID_IF_ADMIN_STATUS="1.3.6.1.2.1.2.2.1.7"
OID_IF_OPER_STATUS="1.3.6.1.2.1.2.2.1.8"
OID_IF_IN_ERRORS="1.3.6.1.2.1.2.2.1.14"
OID_IF_OUT_ERRORS="1.3.6.1.2.1.2.2.1.20"
OID_IF_NAME="1.3.6.1.2.1.31.1.1.1.1"
OID_IF_HIGH_SPEED="1.3.6.1.2.1.31.1.1.1.15"
OID_IF_ALIAS="1.3.6.1.2.1.31.1.1.1.18"

OID_DOT3_STATS_DUPLEX_STATUS="1.3.6.1.2.1.10.7.2.1.19"          # EtherLike-MIB

OID_DOT1D_BASE_PORT_IF_INDEX="1.3.6.1.2.1.17.1.4.1.2"           # BRIDGE-MIB
OID_DOT1D_TP_FDB_PORT="1.3.6.1.2.1.17.4.3.1.2"                  # BRIDGE-MIB

OID_DOT1Q_VLAN_STATIC_NAME="1.3.6.1.2.1.17.7.1.4.3.1.1"         # Q-BRIDGE-MIB, probed only

OID_VM_VLAN="1.3.6.1.4.1.9.9.68.1.2.2.1.2"                      # CISCO-VLAN-MEMBERSHIP-MIB
OID_VLAN_TRUNK_PORT_NATIVE_VLAN="1.3.6.1.4.1.9.9.46.1.6.1.1.5"  # CISCO-VTP-MIB
OID_VLAN_TRUNK_PORT_DYNAMIC_STATUS="1.3.6.1.4.1.9.9.46.1.6.1.1.14"  # CISCO-VTP-MIB

OID_CDP_CACHE_DEVICE_ID="1.3.6.1.4.1.9.9.23.1.2.1.1.6"          # CISCO-CDP-MIB
OID_CDP_CACHE_DEVICE_PORT="1.3.6.1.4.1.9.9.23.1.2.1.1.7"        # CISCO-CDP-MIB

OID_LLDP_LOC_PORT_DESC="1.0.8802.1.1.2.1.3.7.1.4"               # LLDP-MIB, probed only
OID_LLDP_REM_PORT_ID="1.0.8802.1.1.2.1.4.1.1.7"                 # LLDP-MIB
OID_LLDP_REM_SYS_NAME="1.0.8802.1.1.2.1.4.1.1.9"                # LLDP-MIB

OID_PETH_MAIN_PSE_OPER_STATUS="1.3.6.1.2.1.105.1.3.1.1.3"       # POWER-ETHERNET-MIB, probed only
OID_PETH_PSE_PORT_DETECTION_STATUS="1.3.6.1.2.1.105.1.1.1.6"    # POWER-ETHERNET-MIB
OID_CPE_EXT_PSE_PORT_PWR_CONSUMPTION="1.3.6.1.4.1.9.9.402.1.2.1.9"   # CISCO-POWER-ETHERNET-EXT-MIB
OID_CPE_EXT_PSE_PORT_ENT_PHY_INDEX="1.3.6.1.4.1.9.9.402.1.2.1.11"    # CISCO-POWER-ETHERNET-EXT-MIB

OID_ENT_ALIAS_MAPPING_IDENTIFIER="1.3.6.1.2.1.47.1.3.2.1.2"     # ENTITY-MIB

IF_TYPE_ETHERNET_CSMACD="6"
IF_TYPE_IEEE8023AD_LAG="161"

# ---------------------------------------------------------------------------
# _pa_walk BASE_OID: prints "<suffix>\t<value>" for every strict
# descendant of BASE_OID the agent returns. All the actual walking and
# normalising is lib/snmp_common.sh's snmp_walk (decision 71); this is a
# thin reshaping wrapper that turns snmp_walk's full OID into the instance
# suffix every caller below actually wants, the same way
# scripts/port-audit.py's own _suffix() reshapes a Row.oid. On failure
# (SNMP_WALK_LAST_ERROR is not the agent-implements-nothing-here case,
# that's snmp_probe_mib's job below, but an outright failure to talk to
# it at all) it prints nothing and returns snmp_walk's own nonzero status,
# so a caller that checks it, rather than piping straight past it, can
# tell "the agent said nothing exists here" from "nothing came back at
# all" (decision 16's distinction, here for a walk instead of a probe).
# ---------------------------------------------------------------------------

_pa_walk() {
    local base="$1" outfile status oid value
    outfile="$WORK_DIR/.pa_walk_scratch.tsv"
    # Not "if ! snmp_walk ...; then": that negation also rewrites $? for
    # anything read inside the branch (bash reports 0 there whenever the
    # negated command failed), so the real status has to be captured
    # first, unnegated, or the caller sees a false success.
    snmp_walk "$AGENT" "$base" > "$outfile"
    status=$?
    if [[ "$status" -ne 0 ]]; then
        rm -f "$outfile"
        return "$status"
    fi
    while IFS=$'\t' read -r oid value; do
        printf '%s\t%s\n' "${oid#"$base".}" "$value"
    done < "$outfile"
    rm -f "$outfile"
    return 0
}

# _pa_lookup FILE KEY: prints the value for KEY in a "key\tvalue" FILE, or
# ABSENT if not found. The multi-match rule (decision, this round): when a
# key appears more than once (the only case in practice is a local port
# heard from more than one LLDP or CDP neighbour, WORK_DIR/lldp_neighbor.tsv
# and cdp_neighbor.tsv are appended to in walk order), the LAST matching
# row wins, not every matching row concatenated. That is the same rule
# scripts/port-audit.py's dict-keyed maps already apply by construction
# (a later assignment for the same key overwrites the earlier one), and
# every _pa_lookup caller in this file, including the 1:1 tables where the
# distinction never actually fires, goes through the one rule rather than
# each caller guessing.
_pa_lookup() {
    local file="$1" key="$2"
    awk -F'\t' -v k="$key" -v absent="$ABSENT" \
        '$1 == k { val=$2; found=1 } END { print (found ? val : absent) }' "$file"
}

# _pa_enum_label MODULE OBJECT VALUE: the label reference/enums.csv gives
# VALUE for OBJECT in MODULE, read from that file rather than a copy of
# it embedded in this script, so the two never drift apart.
_pa_enum_label() {
    local module="$1" object="$2" value="$3"
    awk -F',' -v m="$module" -v o="$object" -v v="$value" -v absent="$ABSENT" \
        'NR>1 && $1==m && $2==o && $3==v { print $4; found=1 } END { if (!found) print absent }' \
        "$ENUMS_CSV"
}

# ---------------------------------------------------------------------------
# MIB support probing (decision 16): every optional MIB this audit
# depends on, plus Q-BRIDGE-MIB, which this lab's fixture deliberately
# omits so there is a genuine unsupported branch to exercise. Uses
# lib/snmp_common.sh's own snmp_probe_mib rather than a new probe
# mechanism; its "denied" outcome (a VACM/ACL rejection, exit 3) is
# folded into "unreachable" here so this preamble reads identically to
# scripts/port-audit.py's 3-state probe, which has no way to distinguish
# that case from any other request failure.
#
# LLDP-MIB and POWER-ETHERNET-MIB are probed through an always-populated
# object on their *local* side (lldpLocPortDesc, pethMainPseOperStatus),
# not the neighbour-dependent or per-port objects this audit actually
# reads: a switch running LLDP with no neighbour yet, or PoE hardware with
# nothing drawing power, must still report supported, not unsupported
# (decision 72). CISCO-CDP-MIB has no such object cited, only a neighbour
# cache (cdpCacheTable), so it's probed with the "cache" kind below:
# snmp_probe_mib's own "unsupported" (a genuinely empty walk; it cannot
# see the difference between CDP disabled and CDP quiet) is relabelled
# "indeterminate" here rather than trusted as a confident "no."
# ---------------------------------------------------------------------------

MIB_SUPPORT_FILE="$WORK_DIR/mib_support.tsv"

_pa_probe() {
    local name="$1" base_oid="$2" kind="${3:-table}" outcome status
    outcome="$(snmp_probe_mib "$AGENT" "$base_oid")"
    status=$?
    if [[ "$status" -eq 3 ]]; then
        outcome="unreachable"
    fi
    if [[ "$kind" == "cache" && "$outcome" == "unsupported" ]]; then
        outcome="indeterminate"
    fi
    printf '%s\t%s\n' "$name" "$outcome" >> "$MIB_SUPPORT_FILE"
    echo "${name}: ${outcome}" >&2
}

: > "$MIB_SUPPORT_FILE"
_pa_probe "BRIDGE-MIB" "$OID_DOT1D_BASE_PORT_IF_INDEX"
_pa_probe "EtherLike-MIB" "$OID_DOT3_STATS_DUPLEX_STATUS"
_pa_probe "Q-BRIDGE-MIB" "$OID_DOT1Q_VLAN_STATIC_NAME"
_pa_probe "CISCO-VLAN-MEMBERSHIP-MIB" "$OID_VM_VLAN"
_pa_probe "CISCO-VTP-MIB" "$OID_VLAN_TRUNK_PORT_NATIVE_VLAN"
_pa_probe "CISCO-CDP-MIB" "$OID_CDP_CACHE_DEVICE_ID" cache
_pa_probe "LLDP-MIB" "$OID_LLDP_LOC_PORT_DESC"
_pa_probe "POWER-ETHERNET-MIB" "$OID_PETH_MAIN_PSE_OPER_STATUS"
_pa_probe "CISCO-POWER-ETHERNET-EXT-MIB" "$OID_CPE_EXT_PSE_PORT_ENT_PHY_INDEX"
_pa_probe "ENTITY-MIB" "$OID_ENT_ALIAS_MAPPING_IDENTIFIER"

_pa_supported() {
    [[ "$(_pa_lookup "$MIB_SUPPORT_FILE" "$1")" == "supported" ]]
}

# supported OR indeterminate: worth attempting the real walk for (decision
# 72). A genuinely unsupported table just walks empty either way, so
# trying an indeterminate one costs nothing and might find real data.
_pa_supported_or_indeterminate() {
    local outcome
    outcome="$(_pa_lookup "$MIB_SUPPORT_FILE" "$1")"
    [[ "$outcome" == "supported" || "$outcome" == "indeterminate" ]]
}

# ---------------------------------------------------------------------------
# The port list, and every ifTable/ifXTable/EtherLike-MIB column that
# needs no index translation at all.
#
# ifType is walked with an explicit failure check, unlike every other walk
# below: this is the one request an agent that never answers at all (wrong
# address, dropped credential, down) fails on first, and unlike a MIB this
# audit merely doesn't need, "cannot build the port list" is fatal. Without
# this check the script printed a header-only table and exited 0; a reader
# piping that into a spreadsheet reads it as "this switch has no ports,"
# not "the audit never actually ran."
# ---------------------------------------------------------------------------

IFTYPE_FILE="$WORK_DIR/iftype.tsv"
if ! _pa_walk "$OID_IF_TYPE" > "$IFTYPE_FILE"; then
    diag_code="$(snmp_translate_error "$SNMP_WALK_LAST_ERROR")"
    echo "port-audit.sh: $(snmp_explain_error "$diag_code")" >&2
    exit 1
fi

PORTS_FILE="$WORK_DIR/ports.tsv"
awk -F'\t' -v e="$IF_TYPE_ETHERNET_CSMACD" -v l="$IF_TYPE_IEEE8023AD_LAG" \
    '$2==e || $2==l { print $1 }' "$IFTYPE_FILE" | sort -n > "$PORTS_FILE"

IF_NAME_FILE="$WORK_DIR/ifname.tsv"; _pa_walk "$OID_IF_NAME" > "$IF_NAME_FILE"
IF_ALIAS_FILE="$WORK_DIR/ifalias.tsv"; _pa_walk "$OID_IF_ALIAS" > "$IF_ALIAS_FILE"
IF_ADMIN_FILE="$WORK_DIR/ifadmin.tsv"; _pa_walk "$OID_IF_ADMIN_STATUS" > "$IF_ADMIN_FILE"
IF_OPER_FILE="$WORK_DIR/ifoper.tsv"; _pa_walk "$OID_IF_OPER_STATUS" > "$IF_OPER_FILE"
IF_SPEED_FILE="$WORK_DIR/ifspeed.tsv"; _pa_walk "$OID_IF_HIGH_SPEED" > "$IF_SPEED_FILE"
IF_DUPLEX_FILE="$WORK_DIR/ifduplex.tsv"
if _pa_supported "EtherLike-MIB"; then
    _pa_walk "$OID_DOT3_STATS_DUPLEX_STATUS" > "$IF_DUPLEX_FILE"
else
    : > "$IF_DUPLEX_FILE"
fi
IF_IN_ERRORS_FILE="$WORK_DIR/inerrors.tsv"; _pa_walk "$OID_IF_IN_ERRORS" > "$IF_IN_ERRORS_FILE"
IF_OUT_ERRORS_FILE="$WORK_DIR/outerrors.tsv"; _pa_walk "$OID_IF_OUT_ERRORS" > "$IF_OUT_ERRORS_FILE"

# ---------------------------------------------------------------------------
# Mapping 1: bridge port -> ifIndex (BRIDGE-MIB dot1dBasePortIfIndex),
# and its use translating the learned-MAC-address count per port
# (dot1dTpFdbPort). A dot1dTpFdbPort value of 0 means the address isn't
# currently assigned to any port (RFC 4188) and isn't counted. This
# fixture offsets bridge ports from ifIndex by +100 (docs/08), so a
# script that assumed the two were equal would attribute every learned
# address to a bridge port that isn't one of this table's 21 rows, and
# every port's macCount would read zero.
# ---------------------------------------------------------------------------

BRIDGE_MAP_FILE="$WORK_DIR/bridgemap.tsv"
MAC_COUNTS_FILE="$WORK_DIR/maccounts.tsv"
: > "$MAC_COUNTS_FILE"
if _pa_supported "BRIDGE-MIB"; then
    _pa_walk "$OID_DOT1D_BASE_PORT_IF_INDEX" > "$BRIDGE_MAP_FILE"
    _pa_walk "$OID_DOT1D_TP_FDB_PORT" | awk -F'\t' '{print $2}' | awk '$1 != "0"' |
        sort | uniq -c | awk '{print $2"\t"$1}' > "$WORK_DIR/bridgeport_counts.tsv"
    while IFS=$'\t' read -r bridge_port count; do
        [[ -z "$bridge_port" ]] && continue
        ifindex="$(_pa_lookup "$BRIDGE_MAP_FILE" "$bridge_port")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        printf '%s\t%s\n' "$ifindex" "$count" >> "$MAC_COUNTS_FILE"
    done < "$WORK_DIR/bridgeport_counts.tsv"
else
    : > "$BRIDGE_MAP_FILE"
fi

# 0 and ABSENT mean different things (decision, this round): 0 is a port
# BRIDGE-MIB confirmed learned nothing; ABSENT is a port this run never
# got to ask, because BRIDGE-MIB itself came back unsupported. Collapsing
# the two, as this used to, made an unsupported MIB indistinguishable
# from a genuinely idle port.
_pa_mac_count() {
    local ifindex="$1" count
    if ! _pa_supported "BRIDGE-MIB"; then
        printf '%s' "$ABSENT"
        return
    fi
    count="$(_pa_lookup "$MAC_COUNTS_FILE" "$ifindex")"
    [[ "$count" == "$ABSENT" ]] && count=0
    printf '%s' "$count"
}

# ---------------------------------------------------------------------------
# Mapping 2: LLDP local port number -> ifIndex, via the same bridge-port
# translation. lldpRemLocalPortNum is not-accessible on this agent
# (decision 47); its value is the middle component of lldpRemTable's own
# instance OID (lldpRemTimeMark.lldpRemLocalPortNum.lldpRemIndex), read
# from _pa_walk's suffix rather than fetched as a column. On an 802.1Q
# bridge that number equals dot1dBasePort, per LLDP-MIB's own
# LldpPortNumber textual convention, not ifIndex.
#
# cdpCacheIfIndex is also not-accessible (decision 47), but
# CISCO-CDP-MIB's cdpCacheTable is, unlike the bridge/LLDP tables, indexed
# directly by ifIndex: the first component of its own instance OID
# (cdpCacheIfIndex.cdpCacheDeviceIndex) is read as ifIndex with no further
# translation.
# ---------------------------------------------------------------------------

LLDP_NEIGHBOR_FILE="$WORK_DIR/lldp_neighbor.tsv"
LLDP_PORT_FILE="$WORK_DIR/lldp_port.tsv"
: > "$LLDP_NEIGHBOR_FILE"
: > "$LLDP_PORT_FILE"
if _pa_supported "LLDP-MIB" && [[ -s "$BRIDGE_MAP_FILE" ]]; then
    _pa_walk "$OID_LLDP_REM_SYS_NAME" | while IFS=$'\t' read -r suffix value; do
        local_port_num="${suffix#*.}"; local_port_num="${local_port_num%.*}"
        ifindex="$(_pa_lookup "$BRIDGE_MAP_FILE" "$local_port_num")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        printf '%s\t%s\n' "$ifindex" "$value" >> "$LLDP_NEIGHBOR_FILE"
    done
    _pa_walk "$OID_LLDP_REM_PORT_ID" | while IFS=$'\t' read -r suffix value; do
        local_port_num="${suffix#*.}"; local_port_num="${local_port_num%.*}"
        ifindex="$(_pa_lookup "$BRIDGE_MAP_FILE" "$local_port_num")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        printf '%s\t%s\n' "$ifindex" "$value" >> "$LLDP_PORT_FILE"
    done
fi

CDP_NEIGHBOR_FILE="$WORK_DIR/cdp_neighbor.tsv"
CDP_PORT_FILE="$WORK_DIR/cdp_port.tsv"
: > "$CDP_NEIGHBOR_FILE"
: > "$CDP_PORT_FILE"
if _pa_supported_or_indeterminate "CISCO-CDP-MIB"; then
    _pa_walk "$OID_CDP_CACHE_DEVICE_ID" | while IFS=$'\t' read -r suffix value; do
        ifindex="${suffix%.*}"
        printf '%s\t%s\n' "$ifindex" "$value" >> "$CDP_NEIGHBOR_FILE"
    done
    _pa_walk "$OID_CDP_CACHE_DEVICE_PORT" | while IFS=$'\t' read -r suffix value; do
        ifindex="${suffix%.*}"
        printf '%s\t%s\n' "$ifindex" "$value" >> "$CDP_PORT_FILE"
    done
fi

# Why the third field (which protocol actually answered) exists:
# docs/10-port-audit.md, "Why neighborSource exists".
_pa_neighbor() {
    local ifindex="$1" name port
    name="$(_pa_lookup "$LLDP_NEIGHBOR_FILE" "$ifindex")"
    if [[ "$name" != "$ABSENT" ]]; then
        port="$(_pa_lookup "$LLDP_PORT_FILE" "$ifindex")"
        printf '%s\t%s\tlldp' "$name" "$port"
        return
    fi
    name="$(_pa_lookup "$CDP_NEIGHBOR_FILE" "$ifindex")"
    if [[ "$name" != "$ABSENT" ]]; then
        port="$(_pa_lookup "$CDP_PORT_FILE" "$ifindex")"
        printf '%s\t%s\tcdp' "$name" "$port"
        return
    fi
    printf '%s\t%s\t%s' "$ABSENT" "$ABSENT" "$ABSENT"
}

# ---------------------------------------------------------------------------
# VLAN role: access (CISCO-VLAN-MEMBERSHIP-MIB, indexed directly by
# ifIndex) or trunk (CISCO-VTP-MIB's vlanTrunkPortTable, also indexed
# directly by ifIndex, unlike the bridge/LLDP tables above). No
# translation is needed for either; the only decision-47 concern here is
# decoding the not-accessible vlanTrunkPortIfIndex from the instance OID
# instead of ever fetching it, which _pa_walk's suffix already gives us.
# ---------------------------------------------------------------------------

VM_VLAN_FILE="$WORK_DIR/vmvlan.tsv"
TRUNK_NATIVE_FILE="$WORK_DIR/trunknative.tsv"
TRUNK_ROLE_FILE="$WORK_DIR/trunkrole.tsv"
: > "$VM_VLAN_FILE"
: > "$TRUNK_NATIVE_FILE"
: > "$TRUNK_ROLE_FILE"
if _pa_supported "CISCO-VLAN-MEMBERSHIP-MIB"; then
    _pa_walk "$OID_VM_VLAN" > "$VM_VLAN_FILE"
fi
if _pa_supported "CISCO-VTP-MIB"; then
    _pa_walk "$OID_VLAN_TRUNK_PORT_NATIVE_VLAN" > "$TRUNK_NATIVE_FILE"
    _pa_walk "$OID_VLAN_TRUNK_PORT_DYNAMIC_STATUS" | while IFS=$'\t' read -r ifindex value; do
        label="$(_pa_enum_label "CISCO-VTP-MIB" "vlanTrunkPortDynamicStatus" "$value")"
        [[ "$label" == "trunking" ]] && printf '%s\t1\n' "$ifindex" >> "$TRUNK_ROLE_FILE"
    done
fi

_pa_vlan_role() {
    local ifindex="$1" is_trunk native access
    is_trunk="$(_pa_lookup "$TRUNK_ROLE_FILE" "$ifindex")"
    if [[ "$is_trunk" == "1" ]]; then
        native="$(_pa_lookup "$TRUNK_NATIVE_FILE" "$ifindex")"
        printf 'trunk\t%s' "$native"
        return
    fi
    access="$(_pa_lookup "$VM_VLAN_FILE" "$ifindex")"
    if [[ "$access" != "$ABSENT" ]]; then
        printf 'access\t%s' "$access"
        return
    fi
    printf '%s\t%s' "$ABSENT" "$ABSENT"
}

# ---------------------------------------------------------------------------
# Mapping 3: PoE (pethPsePortGroupIndex, pethPsePortIndex) -> ifIndex,
# closed through ENTITY-MIB rather than assumed from the group/port
# numbers, which is documented as merely conventional and unspecified
# (decision 12). cpeExtPsePortEntPhyIndex gives an entPhysicalIndex;
# entAliasMappingIdentifier's value is a full RowPointer OID
# (ifIndex.<N>, i.e. ifTable's own ifIndex column at instance N), whose
# trailing arc is read as the ifIndex.
# ---------------------------------------------------------------------------

POE_ENTPHYS_FILE="$WORK_DIR/poe_entphys.tsv"
POE_IFINDEX_BY_ENTPHYS_FILE="$WORK_DIR/poe_ifindex_by_entphys.tsv"
POE_GROUPPORT_IFINDEX_FILE="$WORK_DIR/poe_groupport_ifindex.tsv"
POE_STATUS_FILE="$WORK_DIR/poe_status.tsv"
POE_DRAW_FILE="$WORK_DIR/poe_draw.tsv"
: > "$POE_ENTPHYS_FILE"
: > "$POE_IFINDEX_BY_ENTPHYS_FILE"
: > "$POE_GROUPPORT_IFINDEX_FILE"
: > "$POE_STATUS_FILE"
: > "$POE_DRAW_FILE"

# ENTITY-MIB closes this mapping's last join (entAliasMappingIdentifier ->
# ifIndex); without it, POE_IFINDEX_BY_ENTPHYS_FILE never gets built and
# every PoE reading is silently unreachable, which used to leave both PoE
# columns at ABSENT with no sign that the reason was a broken ENTITY-MIB
# rather than a switch with no PoE.
if _pa_supported "CISCO-POWER-ETHERNET-EXT-MIB" && _pa_supported "POWER-ETHERNET-MIB" \
    && _pa_supported "ENTITY-MIB"; then
    _pa_walk "$OID_CPE_EXT_PSE_PORT_ENT_PHY_INDEX" > "$POE_ENTPHYS_FILE"
    _pa_walk "$OID_ENT_ALIAS_MAPPING_IDENTIFIER" | while IFS=$'\t' read -r suffix value; do
        ent_phys_index="${suffix%.*}"
        ifindex="${value##*.}"
        printf '%s\t%s\n' "$ent_phys_index" "$ifindex" >> "$POE_IFINDEX_BY_ENTPHYS_FILE"
    done
    while IFS=$'\t' read -r group_port ent_phys_index; do
        ifindex="$(_pa_lookup "$POE_IFINDEX_BY_ENTPHYS_FILE" "$ent_phys_index")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        printf '%s\t%s\n' "$group_port" "$ifindex" >> "$POE_GROUPPORT_IFINDEX_FILE"
    done < "$POE_ENTPHYS_FILE"

    _pa_walk "$OID_PETH_PSE_PORT_DETECTION_STATUS" | while IFS=$'\t' read -r group_port value; do
        ifindex="$(_pa_lookup "$POE_GROUPPORT_IFINDEX_FILE" "$group_port")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        label="$(_pa_enum_label "POWER-ETHERNET-MIB" "pethPsePortDetectionStatus" "$value")"
        printf '%s\t%s\n' "$ifindex" "$label" >> "$POE_STATUS_FILE"
    done
    _pa_walk "$OID_CPE_EXT_PSE_PORT_PWR_CONSUMPTION" | while IFS=$'\t' read -r group_port value; do
        ifindex="$(_pa_lookup "$POE_GROUPPORT_IFINDEX_FILE" "$group_port")"
        [[ "$ifindex" == "$ABSENT" ]] && continue
        printf '%s\t%s\n' "$ifindex" "$value" >> "$POE_DRAW_FILE"
    done
fi

# ---------------------------------------------------------------------------
# Assemble and print.
# ---------------------------------------------------------------------------

printf 'ifIndex\tifName\tifAlias\tadminStatus\toperStatus\tspeedMbps\tduplex\tvlanRole\tvlanId\tneighbor\tneighborPort\tneighborSource\tpoeStatus\tpoeDrawMw\tmacCount\tinErrors\toutErrors\n'

while IFS= read -r ifindex; do
    [[ -z "$ifindex" ]] && continue

    if_name="$(_pa_lookup "$IF_NAME_FILE" "$ifindex")"
    if_alias="$(_pa_lookup "$IF_ALIAS_FILE" "$ifindex")"
    [[ -z "$if_alias" ]] && if_alias="$ABSENT"
    admin_raw="$(_pa_lookup "$IF_ADMIN_FILE" "$ifindex")"
    admin_status="$(_pa_enum_label "IF-MIB" "ifAdminStatus" "$admin_raw")"
    oper_raw="$(_pa_lookup "$IF_OPER_FILE" "$ifindex")"
    oper_status="$(_pa_enum_label "IF-MIB" "ifOperStatus" "$oper_raw")"
    speed="$(_pa_lookup "$IF_SPEED_FILE" "$ifindex")"
    duplex_raw="$(_pa_lookup "$IF_DUPLEX_FILE" "$ifindex")"
    if [[ "$duplex_raw" == "$ABSENT" ]]; then
        duplex="$ABSENT"
    else
        duplex="$(_pa_enum_label "EtherLike-MIB" "dot3StatsDuplexStatus" "$duplex_raw")"
    fi
    in_errors="$(_pa_lookup "$IF_IN_ERRORS_FILE" "$ifindex")"
    out_errors="$(_pa_lookup "$IF_OUT_ERRORS_FILE" "$ifindex")"

    IFS=$'\t' read -r vlan_role vlan_id <<< "$(_pa_vlan_role "$ifindex")"
    IFS=$'\t' read -r neighbor neighbor_port neighbor_source <<< "$(_pa_neighbor "$ifindex")"

    poe_status="$(_pa_lookup "$POE_STATUS_FILE" "$ifindex")"
    poe_draw="$(_pa_lookup "$POE_DRAW_FILE" "$ifindex")"
    mac_count="$(_pa_mac_count "$ifindex")"

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$ifindex" "$if_name" "$if_alias" "$admin_status" "$oper_status" \
        "$speed" "$duplex" "$vlan_role" "$vlan_id" "$neighbor" "$neighbor_port" \
        "$neighbor_source" "$poe_status" "$poe_draw" "$mac_count" "$in_errors" "$out_errors"
done < "$PORTS_FILE"
