#!/usr/bin/env bash
# 04-trunk-configuration.sh: which ports are trunking, their native VLAN
# and allowed list.
#
# Usage: 04-trunk-configuration.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# One walk of CISCO-VTP-MIB's vlanTrunkPortTable. vlanTrunkPortIfIndex,
# the table's own INDEX object, is one of the four objects this
# repository's own MIB modules declare not-accessible (decision 47): a
# real switch never returns it as a value, because the value it would
# carry already exists in the instance OID itself. This recipe never
# fetches it; it decodes the ifIndex directly from each row's own
# instance suffix instead, which on this platform is a single integer,
# because vlanTrunkPortIfIndex genuinely equals ifIndex here (confirmed
# against the lab's own fixture, not assumed).
#
# vlanTrunkPortVlansEnabled is a 128-octet bitmap, one bit per VLAN
# (RFC 2578 -7.7 does not cover this: it is CISCO-VTP-MIB's own
# DESCRIPTION, "the first octet specifies VLANs 0 through 7 ... the
# most significant bit represents the lowest numbered VLAN"), decoded
# here bit by bit rather than printed as an opaque blob. It is fetched
# one instance at a time with snmpget, not through the shared
# uc_walk_column helper: net-snmp wraps a value this long across
# several output lines with nothing marking a continuation, which
# uc_walk_column does not attempt to reassemble (see _lib.sh).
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

# IF-MIB and CISCO-VTP-MIB, all cited in reference/oids.csv. Note what
# is deliberately absent: vlanTrunkPortIfIndex itself (see above).
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_VTP_VLAN_NAME="1.3.6.1.4.1.9.9.46.1.3.1.1.4"
OID_TRUNK_VLANS_ENABLED="1.3.6.1.4.1.9.9.46.1.6.1.1.4"
OID_TRUNK_NATIVE_VLAN="1.3.6.1.4.1.9.9.46.1.6.1.1.5"
OID_TRUNK_DYNAMIC_STATUS="1.3.6.1.4.1.9.9.46.1.6.1.1.14"

dynamic_status_label() {
    # reference/enums.csv: CISCO-VTP-MIB,vlanTrunkPortDynamicStatus
    case "$1" in
        1) printf 'trunking' ;;
        2) printf 'notTrunking' ;;
        *) printf '%s' "$1" ;;
    esac
}

# uc_get_vlans_enabled_list OID
#   OID: the exact instance OID of a vlanTrunkPortVlansEnabled row.
#   Prints the comma-separated, ascending list of VLAN IDs the bitmap
#   marks enabled, or the literal marker FETCH-FAILED, on its own
#   stdout, with a diagnosis on stderr, if the GET did not return a
#   complete 128-octet bitmap. net-snmp wraps this 128-octet value
#   across eight 16-octet lines under -Oqnet; there is exactly one
#   value on this line and every continuation, so joining all of them
#   here (unlike a general-purpose OID scan) cannot fabricate anything
#   -- but a timeout, a denied request, or any other transport failure
#   must not read as "a trunk allowing no VLANs": that is a diagnosis
#   dropped, not just a secret (decision 57's own class of failure).
#   Checks the exit status and the octet count explicitly rather than
#   trusting that a non-empty result means a complete one.
uc_get_vlans_enabled_list() {
    local oid="$1" raw tok dec bit mask byte_idx=0 vlan vlan_list="" status tmp_err err_text octets=0
    tmp_err="$(mktemp "${TMPDIR:-/tmp}/uc_vlans_enabled.XXXXXX" 2>/dev/null)"
    raw="$(MIBS="" snmpget "${SNMP_ARGS[@]}" -t "${UC_TIMEOUT:-2}" -r "${UC_RETRIES:-2}" \
        -Oqnet "$AGENT" "$oid" 2>"$tmp_err")"
    status=$?
    err_text="$(cat "$tmp_err" 2>/dev/null)"
    rm -f "$tmp_err"
    if [[ "$status" -ne 0 ]]; then
        echo "trunk-configuration: fetching $oid failed: $(snmp_explain_error "$(snmp_translate_error "${err_text:-$raw}")")" >&2
        printf 'FETCH-FAILED'
        return 1
    fi
    case "$raw" in
        *\"*) ;;
        *)
            echo "trunk-configuration: fetching $oid returned no bitmap: ${raw:-empty output}" >&2
            printf 'FETCH-FAILED'
            return 1
            ;;
    esac
    raw="${raw#*\"}"
    raw="${raw%\"}"
    for tok in $raw; do
        octets=$((octets + 1))
        dec=$((16#$tok))
        for bit in 0 1 2 3 4 5 6 7; do
            mask=$((0x80 >> bit))
            if ((dec & mask)); then
                vlan=$((byte_idx * 8 + bit))
                if [[ -n "$vlan_list" ]]; then
                    vlan_list="$vlan_list,$vlan"
                else
                    vlan_list="$vlan"
                fi
            fi
        done
        byte_idx=$((byte_idx + 1))
    done
    if [[ "$octets" -ne 128 ]]; then
        echo "trunk-configuration: $oid returned $octets octet(s), not the 128 CISCO-VTP-MIB's own DESCRIPTION defines; printing FETCH-FAILED rather than a truncated list" >&2
        printf 'FETCH-FAILED'
        return 1
    fi
    printf '%s' "$vlan_list"
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trunk-configuration.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_TRUNK_DYNAMIC_STATUS" >"$WORK_DIR/dynamic_status"
uc_walk_column "$OID_TRUNK_NATIVE_VLAN" >"$WORK_DIR/native_vlan"
uc_walk_column "$OID_VTP_VLAN_NAME" >"$WORK_DIR/vtp_vlan_name"

if [[ ! -s "$WORK_DIR/dynamic_status" ]]; then
    echo "trunk-configuration: CISCO-VTP-MIB::vlanTrunkPortTable returned nothing from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

lookup() {
    awk -F'\t' -v k="$2" '$1==k{print $2}' "$1"
}

# vtpVlanName's instance is "managementDomainIndex.vtpVlanIndex"; only
# the VLAN ID (the part after the first dot) is needed here.
vtp_name_for_vlan() {
    local vlan_id="$1"
    awk -F'\t' -v v="$vlan_id" '{n=split($1,a,"."); if (a[n]==v) print $2}' "$WORK_DIR/vtp_vlan_name"
}

printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "ifIndex" "ifDescr" "trunkStatus" "nativeVlan" "nativeVlanName" "vlansEnabled"
while IFS=$'\t' read -r if_index status; do
    descr="$(lookup "$WORK_DIR/descr" "$if_index")"
    native="$(lookup "$WORK_DIR/native_vlan" "$if_index")"
    native_name="$(vtp_name_for_vlan "$native")"
    enabled="$(uc_get_vlans_enabled_list "${OID_TRUNK_VLANS_ENABLED}.${if_index}")"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$if_index" "$descr" "$(dynamic_status_label "$status")" "$native" "$native_name" "$enabled"
done <"$WORK_DIR/dynamic_status" | sort -t $'\t' -k1,1n
