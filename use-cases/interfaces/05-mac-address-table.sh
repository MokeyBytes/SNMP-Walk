#!/usr/bin/env bash
# 05-mac-address-table.sh: what is learned where, resolved to real
# interfaces.
#
# Usage: 05-mac-address-table.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# One walk of BRIDGE-MIB's dot1dTpFdbTable (RFC 4188). Bridge port is
# not ifIndex: dot1dTpFdbPort returns a dot1dBasePort, the bridge's own
# internal 1..N port numbering, and this recipe translates every one of
# them through dot1dBasePortIfIndex before printing, rather than
# assuming the two numbering schemes coincide. The MAC address itself
# is never fetched as a value: dot1dTpFdbAddress is indexed by itself
# (RFC 4188's own INDEX clause), so the six decimal arcs already sitting
# in each row's instance suffix are the address, decoded here exactly
# the way docs/03-reading-oids-and-tables.md works the same example by
# hand: six fixed-length octets, hex from decimal, colon-joined.
#
# The per-VLAN read technique -- community "public@VLAN" for v2c, an
# SNMPv3 context named "vlan-VLAN" for v3 -- is documented by Cisco in
# general and would scope this same table to one VLAN's forwarding
# database instead of every VLAN's flattened together. It is UNVERIFIED
# on this platform and release (decision 15): the command syntax is
# confirmed generic, but Cisco's own C9300/17.x-specific confirmation
# rests on a community forum thread, not a primary source, and this
# repository's own offline lab has no per-VLAN separation to demonstrate
# it against even if it were confirmed -- one community, one fixture,
# no VLAN-scoped view. What would settle it: a primary Cisco source
# naming the C9300 platform explicitly, or running it against real
# hardware. This recipe therefore uses the technique that is both
# confirmed and demonstrable: the global BRIDGE-MIB walk below.
#
# Every OID below is cited in reference/oids.csv.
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

# IF-MIB and BRIDGE-MIB, all cited in reference/oids.csv.
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_DOT1D_BASE_PORT_IF_INDEX="1.3.6.1.2.1.17.1.4.1.2"
OID_DOT1D_TP_FDB_PORT="1.3.6.1.2.1.17.4.3.1.2"
OID_DOT1D_TP_FDB_STATUS="1.3.6.1.2.1.17.4.3.1.3"

fdb_status_label() {
    # reference/enums.csv: BRIDGE-MIB,dot1dTpFdbStatus
    case "$1" in
        1) printf 'other' ;;
        2) printf 'invalid' ;;
        3) printf 'learned' ;;
        4) printf 'self' ;;
        5) printf 'mgmt' ;;
        *) printf '%s' "$1" ;;
    esac
}

# mac_from_index_suffix SUFFIX
#   SUFFIX: the six dot-separated decimal octets dot1dTpFdbAddress's own
#   INDEX clause puts in the instance OID (RFC 2578 s7.7's fixed-length
#   OCTET STRING rule; worked by hand in docs/03). Prints the address as
#   six lowercase hex octets, colon-joined, matching render_octets.
mac_from_index_suffix() {
    local suffix="$1" IFS=. octet out=""
    for octet in $suffix; do
        if [[ -n "$out" ]]; then
            out="$out:"
        fi
        out="$out$(printf '%02x' "$octet")"
    done
    printf '%s' "$out"
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-address-table.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_DOT1D_BASE_PORT_IF_INDEX" >"$WORK_DIR/base_port_ifindex"
uc_walk_column "$OID_DOT1D_TP_FDB_PORT" >"$WORK_DIR/fdb_port"
uc_walk_column "$OID_DOT1D_TP_FDB_STATUS" >"$WORK_DIR/fdb_status"

if [[ ! -s "$WORK_DIR/fdb_port" ]]; then
    echo "mac-address-table: BRIDGE-MIB::dot1dTpFdbTable returned nothing from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

lookup() {
    awk -F'\t' -v k="$2" '$1==k{print $2}' "$1"
}

printf '%s\t%s\t%s\t%s\t%s\n' "macAddress" "bridgePort" "ifIndex" "ifDescr" "status"
while IFS=$'\t' read -r suffix bridge_port; do
    mac="$(mac_from_index_suffix "$suffix")"
    status="$(lookup "$WORK_DIR/fdb_status" "$suffix")"
    if_index="$(lookup "$WORK_DIR/base_port_ifindex" "$bridge_port")"
    descr=""
    if [[ -n "$if_index" ]]; then
        descr="$(lookup "$WORK_DIR/descr" "$if_index")"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$mac" "$bridge_port" "${if_index:-unmapped}" "$descr" "$(fdb_status_label "$status")"
done <"$WORK_DIR/fdb_port" | sort -t $'\t' -k1,1
