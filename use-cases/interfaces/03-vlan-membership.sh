#!/usr/bin/env bash
# 03-vlan-membership.sh: which access VLAN each port is in.
#
# Usage: 03-vlan-membership.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# One walk of CISCO-VLAN-MEMBERSHIP-MIB's vmMembershipTable, indexed
# directly by ifIndex -- no translation table needed, unlike three of
# this directory's other five recipes. vmVlan is the access VLAN;
# vmVlanType and vmPortStatus are resolved from their integer encoding
# to the labels reference/enums.csv gives them. Trunk ports are not
# represented in this table at all (the MIB's own description says so);
# see 04-trunk-configuration.sh for those. The standards-track
# alternative, Q-BRIDGE-MIB, is probed first (decision 16) and reported
# unsupported rather than silently skipped: it is cited in
# reference/oids.csv but this repository's own fixture, matching what
# reference/mib-support-notes.md documents about this platform, does not
# populate it. Every OID below is cited in reference/oids.csv.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/snmp_common.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_lib.sh"

if [[ $# -lt 2 ]]; then
    echo "usage: $(basename "$0") CREDENTIALS_FILE AGENT" >&2
    exit 2
fi
CREDENTIALS_FILE="$1"
AGENT="$2"
if ! snmp_check_arg_order "$CREDENTIALS_FILE" "$AGENT" "$(basename "$0")"; then
    exit 2
fi

snmp_load_credentials "$CREDENTIALS_FILE" || exit 1
snmp_build_args || exit 1

# IF-MIB, CISCO-VLAN-MEMBERSHIP-MIB and Q-BRIDGE-MIB, all cited in
# reference/oids.csv.
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_VM_VLAN_TYPE="1.3.6.1.4.1.9.9.68.1.2.2.1.1"
OID_VM_VLAN="1.3.6.1.4.1.9.9.68.1.2.2.1.2"
OID_VM_PORT_STATUS="1.3.6.1.4.1.9.9.68.1.2.2.1.3"
OID_Q_BRIDGE_VLAN_STATIC_NAME="1.3.6.1.2.1.17.7.1.4.3.1.1"

vlan_type_label() {
    # reference/enums.csv: CISCO-VLAN-MEMBERSHIP-MIB,vmVlanType
    case "$1" in
        1) printf 'static' ;;
        2) printf 'dynamic' ;;
        3) printf 'multiVlan' ;;
        *) printf '%s' "$1" ;;
    esac
}

port_status_label() {
    # reference/enums.csv: CISCO-VLAN-MEMBERSHIP-MIB,vmPortStatus
    case "$1" in
        1) printf 'inactive' ;;
        2) printf 'active' ;;
        3) printf 'shutdown' ;;
        *) printf '%s' "$1" ;;
    esac
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vlan-membership.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_VM_VLAN_TYPE" >"$WORK_DIR/vlan_type"
uc_walk_column "$OID_VM_VLAN" >"$WORK_DIR/vlan"
uc_walk_column "$OID_VM_PORT_STATUS" >"$WORK_DIR/port_status"

if [[ ! -s "$WORK_DIR/vlan" ]]; then
    echo "vlan-membership: CISCO-VLAN-MEMBERSHIP-MIB::vmMembershipTable returned nothing from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

qbridge_state="$(snmp_probe_mib "$AGENT" "$OID_Q_BRIDGE_VLAN_STATIC_NAME" 2>/dev/null)"
if [[ "$qbridge_state" != "supported" ]]; then
    echo "vlan-membership: Q-BRIDGE-MIB::dot1qVlanStaticName is $qbridge_state on this agent; CISCO-VLAN-MEMBERSHIP-MIB used instead" >&2
fi

lookup() {
    awk -F'\t' -v k="$2" '$1==k{print $2}' "$1"
}

printf '%s\t%s\t%s\t%s\t%s\n' "ifIndex" "ifDescr" "vmVlan" "vmVlanType" "vmPortStatus"
while IFS=$'\t' read -r if_index vlan; do
    descr="$(lookup "$WORK_DIR/descr" "$if_index")"
    vtype="$(lookup "$WORK_DIR/vlan_type" "$if_index")"
    pstatus="$(lookup "$WORK_DIR/port_status" "$if_index")"
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$if_index" "$descr" "$vlan" "$(vlan_type_label "$vtype")" "$(port_status_label "$pstatus")"
done <"$WORK_DIR/vlan" | sort -t $'\t' -k1,1n
