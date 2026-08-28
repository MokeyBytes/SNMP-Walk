#!/usr/bin/env bash
# 02-error-counters.sh: which ports are actually erroring, and on what.
#
# Usage: 02-error-counters.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# One walk each of IF-MIB's ifInErrors/ifOutErrors/ifInDiscards/
# ifOutDiscards (RFC 2863) and EtherLike-MIB's dot3StatsFCSErrors
# (RFC 3635), joined on ifIndex -- dot3StatsIndex equals the
# corresponding ifIndex on a point-to-point MAC-layer port, so this join
# needs no translation table. Only ports with at least one non-zero
# counter print, which is the point: a port audit lists every port,
# this recipe answers "which ones need attention". EtherLike-MIB is
# probed first (decision 16) and reported unsupported, never blank, if
# the agent does not implement it. Every OID below is cited in
# reference/oids.csv.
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

# IF-MIB and EtherLike-MIB, all cited in reference/oids.csv
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_IF_IN_ERRORS="1.3.6.1.2.1.2.2.1.14"
OID_IF_OUT_ERRORS="1.3.6.1.2.1.2.2.1.20"
OID_IF_IN_DISCARDS="1.3.6.1.2.1.2.2.1.13"
OID_IF_OUT_DISCARDS="1.3.6.1.2.1.2.2.1.19"
OID_DOT3_STATS_FCS_ERRORS="1.3.6.1.2.1.10.7.2.1.3"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/error-counters.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_IF_IN_ERRORS" >"$WORK_DIR/in_errors"
uc_walk_column "$OID_IF_OUT_ERRORS" >"$WORK_DIR/out_errors"
uc_walk_column "$OID_IF_IN_DISCARDS" >"$WORK_DIR/in_discards"
uc_walk_column "$OID_IF_OUT_DISCARDS" >"$WORK_DIR/out_discards"

if [[ ! -s "$WORK_DIR/descr" ]]; then
    echo "error-counters: IF-MIB::ifDescr returned nothing from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

etherlike_supported=1
etherlike_state="$(snmp_probe_mib "$AGENT" "$OID_DOT3_STATS_FCS_ERRORS" 2>/dev/null)"
if [[ "$etherlike_state" != "supported" ]]; then
    etherlike_supported=0
fi
if [[ "$etherlike_supported" -eq 1 ]]; then
    uc_walk_column "$OID_DOT3_STATS_FCS_ERRORS" >"$WORK_DIR/fcs_errors"
else
    : >"$WORK_DIR/fcs_errors"
    echo "error-counters: EtherLike-MIB::dot3StatsFCSErrors is $etherlike_state on this agent; FCS column reports that instead of a count" >&2
fi

lookup() {
    awk -F'\t' -v k="$2" '$1==k{print $2}' "$1"
}

printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "ifIndex" "ifDescr" "ifInErrors" "ifOutErrors" "ifInDiscards" "ifOutDiscards" "dot3StatsFCSErrors"

while IFS=$'\t' read -r if_index descr; do
    in_err="$(lookup "$WORK_DIR/in_errors" "$if_index")"
    out_err="$(lookup "$WORK_DIR/out_errors" "$if_index")"
    in_disc="$(lookup "$WORK_DIR/in_discards" "$if_index")"
    out_disc="$(lookup "$WORK_DIR/out_discards" "$if_index")"
    fcs_err="$(lookup "$WORK_DIR/fcs_errors" "$if_index")"
    in_err="${in_err:-0}"
    out_err="${out_err:-0}"
    in_disc="${in_disc:-0}"
    out_disc="${out_disc:-0}"
    total=$((in_err + out_err + in_disc + out_disc))
    if [[ "$etherlike_supported" -eq 1 ]]; then
        fcs_display="${fcs_err:-0}"
        total=$((total + fcs_display))
    else
        fcs_display="$etherlike_state"
    fi
    if [[ "$total" -gt 0 ]]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$if_index" "$descr" "$in_err" "$out_err" "$in_disc" "$out_disc" "$fcs_display"
    fi
done <"$WORK_DIR/descr"
