#!/usr/bin/env bash
# Recipe 4: environmentals, power supplies and fans.
#
# Finds power-supply and fan entities the honest way, from ENTITY-MIB's
# own entPhysicalClass (powerSupply(6), fan(7); RFC 4133), rather than
# assuming an index. Power state comes from
# CISCO-ENTITY-FRU-CONTROL-MIB's cefcFRUPowerOperStatus. Fan state is
# supposed to come from the same MIB's cefcFanTrayOperStatus, added to
# reference/oids.csv specifically so this recipe could try it, and on
# this lab it is genuinely unsupported (decision 16: probe, never assume),
# so this script reports the fan entity as present without an operational
# status, rather than inventing one. It also probes the legacy
# CISCO-ENVMON-MIB path, unsupported here too.
#
# See 04-environmentals.py for the same recipe in Python.
#
# Usage: 04-environmentals.sh AGENT CREDENTIALS_FILE

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "Environmentals: power supplies and fans, from ENTITY-MIB plus CISCO-ENTITY-FRU-CONTROL-MIB." "$@"

echo "Environmentals for $AGENT"
echo

classes="$(recipe_walk 1.3.6.1.2.1.47.1.1.1.1.5)"
if [[ -z "$classes" ]]; then
    echo "none found (no entPhysicalTable row returned by this agent)"
    echo
    recipe_simulated_notice
    exit 0
fi

echo "Power supplies (ENTITY-MIB entPhysicalClass=powerSupply(6), CISCO-ENTITY-FRU-CONTROL-MIB cefcFRUPowerOperStatus):"
power_indices="$(printf '%s\n' "$classes" | awk '$2==6{print $1}')"
if [[ -z "$power_indices" ]]; then
    echo "  none found (no entPhysicalClass=powerSupply row on this agent)"
else
    while IFS= read -r idx; do
        [[ -z "$idx" ]] && continue
        name="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.7.$idx")" || name="entPhysicalIndex $idx"
        status_raw="$(recipe_get_value "1.3.6.1.4.1.9.9.117.1.1.2.1.2.$idx")" || status_raw=""
        if [[ -z "$status_raw" ]]; then
            echo "  $name (entPhysicalIndex $idx): unsupported (cefcFRUPowerOperStatus not implemented for this entity)"
        else
            label="$(recipe_enum_label CISCO-ENTITY-FRU-CONTROL-MIB cefcFRUPowerOperStatus "$status_raw")"
            echo "  $name (entPhysicalIndex $idx): $label"
        fi
    done <<< "$power_indices"
fi
echo

echo "Fans (ENTITY-MIB entPhysicalClass=fan(7)):"
fan_indices="$(printf '%s\n' "$classes" | awk '$2==7{print $1}')"
if [[ -z "$fan_indices" ]]; then
    echo "  none found (no entPhysicalClass=fan row on this agent)"
else
    while IFS= read -r idx; do
        [[ -z "$idx" ]] && continue
        name="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.7.$idx")" || name="entPhysicalIndex $idx"
        status_raw="$(recipe_get_value "1.3.6.1.4.1.9.9.117.1.4.1.1.1.$idx")" || status_raw=""
        if [[ -z "$status_raw" ]]; then
            echo "  $name (entPhysicalIndex $idx): present, but cefcFanTrayOperStatus is unsupported on this agent (probe, never assume)"
        else
            label="$(recipe_enum_label CISCO-ENTITY-FRU-CONTROL-MIB cefcFanTrayOperStatus "$status_raw")"
            echo "  $name (entPhysicalIndex $idx): $label"
        fi
    done <<< "$fan_indices"
fi
echo

echo "Legacy path (CISCO-ENVMON-MIB, superseded by CISCO-ENTITY-FRU-CONTROL-MIB / CISCO-ENTITY-SENSOR-MIB on IOS-XE):"
# A bounded walk of one column (ciscoEnvMonSupplyState, cited in
# reference/oids.csv) rather than the whole MIB root, and never a GET on
# a guessed row instance (decision 72). _recipe_lib.py's
# probe_populated_column walks the same column, so the two languages
# cannot disagree by guessing different rows.
envmon_probe="$(snmp_probe_mib "$AGENT" 1.3.6.1.4.1.9.9.13.1.5.1.3)"
case "$envmon_probe" in
    supported) echo "  supported on this agent, but this recipe reads the paths above instead" ;;
    unsupported) echo "  unsupported: agent does not implement CISCO-ENVMON-MIB (probe, never assume)" ;;
    *) echo "  $envmon_probe: could not determine support" ;;
esac
echo
recipe_simulated_notice
