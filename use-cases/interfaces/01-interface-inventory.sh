#!/usr/bin/env bash
# 01-interface-inventory.sh: what ports exist, their names, aliases and
# operational state.
#
# Usage: 01-interface-inventory.sh CREDENTIALS_FILE AGENT
#   CREDENTIALS_FILE   a KEY=VALUE credentials file; see
#                      lib/snmp_credentials.example and docs/05
#   AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161
#
# One walk of IF-MIB's ifTable and ifXTable (RFC 2863), joined on
# ifIndex: ifDescr (the fixed vendor/type string), ifName (the short
# CLI-style name), ifAlias (the operator-set description, the closest
# thing to a port label), and both admin and operational status,
# resolved from their integer encoding to the label reference/enums.csv
# gives them. Every OID below is cited in reference/oids.csv.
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

# IF-MIB, all cited in reference/oids.csv
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_IF_ADMIN_STATUS="1.3.6.1.2.1.2.2.1.7"
OID_IF_OPER_STATUS="1.3.6.1.2.1.2.2.1.8"
OID_IF_NAME="1.3.6.1.2.1.31.1.1.1.1"
OID_IF_ALIAS="1.3.6.1.2.1.31.1.1.1.18"

status_label() {
    # reference/enums.csv: IF-MIB,ifAdminStatus / ifOperStatus. Both
    # objects share the same three low values; ifOperStatus alone adds
    # 4-7, so one table serves either column.
    case "$1" in
        1) printf 'up' ;;
        2) printf 'down' ;;
        3) printf 'testing' ;;
        4) printf 'unknown' ;;
        5) printf 'dormant' ;;
        6) printf 'notPresent' ;;
        7) printf 'lowerLayerDown' ;;
        *) printf '%s' "$1" ;;
    esac
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/interface-inventory.XXXXXX")"
trap 'rm -rf "$WORK_DIR"; snmp_cleanup_credentials' EXIT

uc_walk_column "$OID_IF_DESCR" >"$WORK_DIR/descr"
uc_walk_column "$OID_IF_NAME" >"$WORK_DIR/name"
uc_walk_column "$OID_IF_ALIAS" >"$WORK_DIR/alias"
uc_walk_column "$OID_IF_ADMIN_STATUS" >"$WORK_DIR/admin"
uc_walk_column "$OID_IF_OPER_STATUS" >"$WORK_DIR/oper"

if [[ ! -s "$WORK_DIR/descr" ]]; then
    echo "interface-inventory: IF-MIB::ifDescr returned nothing from $AGENT (unsupported or unreachable)" >&2
    exit 1
fi

printf '%s\t%s\t%s\t%s\t%s\n' "ifIndex" "ifDescr" "ifName" "ifAlias" "adminStatus/operStatus"
while IFS=$'\t' read -r if_index descr; do
    name="$(awk -F'\t' -v k="$if_index" '$1==k{print $2}' "$WORK_DIR/name")"
    alias_val="$(awk -F'\t' -v k="$if_index" '$1==k{print $2}' "$WORK_DIR/alias")"
    admin="$(awk -F'\t' -v k="$if_index" '$1==k{print $2}' "$WORK_DIR/admin")"
    oper="$(awk -F'\t' -v k="$if_index" '$1==k{print $2}' "$WORK_DIR/oper")"
    printf '%s\t%s\t%s\t%s\t%s/%s\n' \
        "$if_index" "$descr" "$name" "$alias_val" \
        "$(status_label "$admin")" "$(status_label "$oper")"
done <"$WORK_DIR/descr"
