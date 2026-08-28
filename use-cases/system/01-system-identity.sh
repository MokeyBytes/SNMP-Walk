#!/usr/bin/env bash
# Recipe 1: system identity. What does this device say it is?
#
# Walks the seven SNMPv2-MIB system scalars (RFC 3418) and decodes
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
sys_name="$(recipe_get_value 1.3.6.1.2.1.1.5.0)" || sys_name="(not set)"
sys_contact="$(recipe_get_value 1.3.6.1.2.1.1.4.0)" || sys_contact="(not set)"
sys_location="$(recipe_get_value 1.3.6.1.2.1.1.6.0)" || sys_location="(not set)"
sys_services="$(recipe_get_value 1.3.6.1.2.1.1.7.0)" || sys_services="(not set)"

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
