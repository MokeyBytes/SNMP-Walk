#!/usr/bin/env bash
# Recipe 1: system identity. What does this device say it is?
#
# Walks the six SNMPv2-MIB system scalars (RFC 3418) and decodes
# sysObjectID to a product name using reference/oids.csv's own
# CISCO-PRODUCTS-MIB rows, rather than a hardcoded lookup table: this
# script cannot print a model name reference/oids.csv doesn't already
# cite. See 01-system-identity.py for the same recipe in Python.
#
# Usage: 01-system-identity.sh AGENT CREDENTIALS_FILE

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "System identity: sysDescr, sysObjectID (decoded), sysName, sysContact, sysLocation, sysServices." "$@"

sys_descr="$(recipe_get_value 1.3.6.1.2.1.1.1.0)" || { echo "sysDescr: agent has no such object" >&2; exit 1; }
sys_object_id="$(recipe_get_value 1.3.6.1.2.1.1.2.0)" || { echo "sysObjectID: agent has no such object" >&2; exit 1; }
# recipe_get_value's exit status only tells us the object was absent; an
# empty string is a successful fetch, and net-snmp returns exactly that
# for an unconfigured sysContact/sysLocation on a real switch (the normal
# state, not an error). Both a failed fetch and an empty value fall
# through to "(not set)" here, matching _recipe_lib.py's "or" on the same
# four scalars: neither language may print one for absence and the other
# for an empty string.
sys_name="$(recipe_get_value 1.3.6.1.2.1.1.5.0)" || sys_name=""
sys_contact="$(recipe_get_value 1.3.6.1.2.1.1.4.0)" || sys_contact=""
sys_location="$(recipe_get_value 1.3.6.1.2.1.1.6.0)" || sys_location=""
sys_services="$(recipe_get_value 1.3.6.1.2.1.1.7.0)" || sys_services=""
[[ -z "$sys_name" ]] && sys_name="(not set)"
[[ -z "$sys_contact" ]] && sys_contact="(not set)"
[[ -z "$sys_location" ]] && sys_location="(not set)"
[[ -z "$sys_services" ]] && sys_services="(not set)"

decoded="$(recipe_decode_sys_object_id "$sys_object_id")" || decoded=""

echo "System identity for $AGENT"
echo "  sysDescr:     $sys_descr"
if [[ -n "$decoded" ]]; then
    echo "  sysObjectID:  $sys_object_id -> $decoded (reference/oids.csv)"
else
    echo "  sysObjectID:  $sys_object_id -> no product identity in reference/oids.csv matches this OID; model unrecognised"
fi
echo "  sysName:      $sys_name"
echo "  sysContact:   $sys_contact"
echo "  sysLocation:  $sys_location"
echo "  sysServices:  $sys_services"
echo
recipe_simulated_notice
