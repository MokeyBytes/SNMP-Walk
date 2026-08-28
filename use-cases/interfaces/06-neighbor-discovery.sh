#!/usr/bin/env bash
# 06-neighbor-discovery.sh: what is connected, via both LLDP and CDP.
#
# Usage: 06-neighbor-discovery.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# Two walks, one table each, both joined back to ifIndex, neither the
# same way: CISCO-CDP-MIB's cdpCacheTable and LLDP-MIB's lldpRemTable.
#
# cdpCacheIfIndex and cdpCacheDeviceIndex are both objects this
# repository's own MIB modules declare not-accessible (decision 47): a
# real switch never returns either as a value, because they already
# exist in the instance OID itself. cdpCacheTable's own INDEX is
# { cdpCacheIfIndex, cdpCacheDeviceIndex }, so a row's instance suffix
# is "IFINDEX.DEVICEINDEX", and cdpCacheIfIndex genuinely is ifIndex
# already (the citation table's own note on this row); no translation
# table is needed, unlike LLDP below.
#
# lldpLocPortNum is the fourth such object, and LLDP-MIB's own
# LldpPortNumber DESCRIPTION states plainly that "a port number has no
# mandatory relationship to an InterfaceIndex object", and that on an
# 802.1D/802.1Q bridge such as this switch, it equals dot1dBasePort
# instead. lldpRemTable's INDEX is
# { lldpRemTimeMark, lldpRemLocalPortNum, lldpRemIndex }: the middle
# component of each row's three-part instance suffix is that bridge
# port number, translated through BRIDGE-MIB's dot1dBasePortIfIndex --
# the same translation 05-mac-address-table.sh uses, because it is the
# same underlying bridge port numbering, not a coincidence.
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

# IF-MIB, BRIDGE-MIB, CISCO-CDP-MIB and LLDP-MIB, all cited in
# reference/oids.csv. Note what is deliberately absent: cdpCacheIfIndex,
# cdpCacheDeviceIndex and lldpLocPortNum themselves (see above).
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_DOT1D_BASE_PORT_IF_INDEX="1.3.6.1.2.1.17.1.4.1.2"
OID_CDP_CACHE_ADDRESS="1.3.6.1.4.1.9.9.23.1.2.1.1.4"
OID_CDP_CACHE_DEVICE_ID="1.3.6.1.4.1.9.9.23.1.2.1.1.6"
OID_CDP_CACHE_DEVICE_PORT="1.3.6.1.4.1.9.9.23.1.2.1.1.7"
OID_CDP_CACHE_PLATFORM="1.3.6.1.4.1.9.9.23.1.2.1.1.8"
OID_LLDP_REM_CHASSIS_ID="1.0.8802.1.1.2.1.4.1.1.5"
OID_LLDP_REM_PORT_ID="1.0.8802.1.1.2.1.4.1.1.7"
OID_LLDP_REM_SYS_NAME="1.0.8802.1.1.2.1.4.1.1.9"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/neighbor-discovery.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_DOT1D_BASE_PORT_IF_INDEX" >"$WORK_DIR/base_port_ifindex"
uc_walk_column "$OID_CDP_CACHE_ADDRESS" >"$WORK_DIR/cdp_address"
uc_walk_column "$OID_CDP_CACHE_DEVICE_ID" >"$WORK_DIR/cdp_device_id"
uc_walk_column "$OID_CDP_CACHE_DEVICE_PORT" >"$WORK_DIR/cdp_device_port"
uc_walk_column "$OID_CDP_CACHE_PLATFORM" >"$WORK_DIR/cdp_platform"
uc_walk_column "$OID_LLDP_REM_CHASSIS_ID" >"$WORK_DIR/lldp_chassis_id"
uc_walk_column "$OID_LLDP_REM_PORT_ID" >"$WORK_DIR/lldp_port_id"
uc_walk_column "$OID_LLDP_REM_SYS_NAME" >"$WORK_DIR/lldp_sys_name"

if [[ ! -s "$WORK_DIR/cdp_device_id" && ! -s "$WORK_DIR/lldp_sys_name" ]]; then
    echo "neighbor-discovery: neither CISCO-CDP-MIB::cdpCacheTable nor LLDP-MIB::lldpRemTable returned anything from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

lookup() {
    awk -F'\t' -v k="$2" '$1==k{print $2}' "$1"
}

field() {
    # field SUFFIX N: the Nth dot-separated component of an instance
    # suffix, 1-indexed.
    printf '%s' "$1" | awk -F. -v n="$2" '{print $n}'
}

printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "protocol" "ifIndex" "ifDescr" "neighborId" "neighborAddress" "neighborPort" "platform"

{
    if [[ -s "$WORK_DIR/cdp_device_id" ]]; then
        while IFS=$'\t' read -r suffix device_id; do
            if_index="$(field "$suffix" 1)"
            descr="$(lookup "$WORK_DIR/descr" "$if_index")"
            address="$(lookup "$WORK_DIR/cdp_address" "$suffix")"
            port="$(lookup "$WORK_DIR/cdp_device_port" "$suffix")"
            platform="$(lookup "$WORK_DIR/cdp_platform" "$suffix")"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "cdp" "$if_index" "$descr" "$device_id" "$address" "$port" "$platform"
        done <"$WORK_DIR/cdp_device_id"
    fi

    if [[ -s "$WORK_DIR/lldp_sys_name" ]]; then
        while IFS=$'\t' read -r suffix sys_name; do
            local_port_num="$(field "$suffix" 2)"
            if_index="$(lookup "$WORK_DIR/base_port_ifindex" "$local_port_num")"
            descr=""
            if [[ -n "$if_index" ]]; then
                descr="$(lookup "$WORK_DIR/descr" "$if_index")"
            fi
            chassis_id="$(lookup "$WORK_DIR/lldp_chassis_id" "$suffix")"
            port_id="$(lookup "$WORK_DIR/lldp_port_id" "$suffix")"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "lldp" "${if_index:-unmapped}" "$descr" "$sys_name" "$chassis_id" "$port_id" ""
        done <"$WORK_DIR/lldp_sys_name"
    fi
} | sort -s -t $'\t' -k1,1 -k2,2n
# -s (stable): when two neighbours share a port, cdpCacheDeviceIndex is
# ordinary in the field and both rows tie on protocol+ifIndex. Without
# -s, sort falls back to comparing the rest of the line, which is not
# the same order the Python counterpart's stable sort on
# (protocol, int(ifIndex)) produces.
