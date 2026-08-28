#!/usr/bin/env bash
# Recipe 5: transceiver optics.
#
# Finds the sensors that belong to a transceiver, rather than any sensor
# on the box, by walking ENTITY-MIB's own containment tree
# (entPhysicalContainedIn) and entPhysicalClass: a sensor(8) entity whose
# immediate parent is itself a module(9) entity is a transceiver DOM
# reading; a sensor whose parent is the chassis(3) directly (this lab's
# two ambient temperature sensors) is not. For each qualifying sensor this
# applies the entSensorValue/Scale/Precision arithmetic
# (reference/oids.csv's entSensorValue row) rather than printing the raw
# integer.
#
# Decision 27 is open: this platform's currently shipped sensor MIB,
# CISCO-ENTITY-SENSOR-MIB, has no decibel-milliwatt type at all: its
# entSensorType enumeration ends at specialEnum(13) and the string "dBm"
# appears nowhere in the module. This script never prints a dBm figure. A
# watts(6) reading is shown in this platform's own base unit (watts) and
# in the conventional transceiver unit (milliwatts, the same number
# shifted three decimal places); converting further to dBm
# (10 x log10(power_in_mW)) is the reader's own arithmetic on that linear
# value, not something this MIB reports.
#
# See 05-optics.py for the same recipe in Python.
#
# Usage: 05-optics.sh AGENT CREDENTIALS_FILE

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "Transceiver optics: CISCO-ENTITY-SENSOR-MIB readings for sensors contained in a module, decoded through the value/scale/precision arithmetic. No dBm (decision 27: this MIB has no such type)." "$@"

_lookup() {
    # $1 = multi-line "INDEX VALUE" table, $2 = index. Prints the value,
    # or nothing. ("x" $1) == ("x" i) forces a string comparison: awk's ==
    # compares strnum operands numerically, and a two-part index elsewhere
    # in this directory (cempMemPoolTable) makes that reachable ("1000.1"
    # matching "1000.10"); this table's index is single-part, but the same
    # comparison is used here for consistency with 03-cpu-memory.sh.
    printf '%s\n' "$1" | awk -v i="$2" '("x" $1) == ("x" i) {print $2; exit}'
}

echo "Transceiver optics for $AGENT"
echo

classes="$(recipe_walk 1.3.6.1.2.1.47.1.1.1.1.5)"
contained="$(recipe_walk 1.3.6.1.2.1.47.1.1.1.1.4)"
types="$(recipe_walk 1.3.6.1.4.1.9.9.91.1.1.1.1.1)"
scales="$(recipe_walk 1.3.6.1.4.1.9.9.91.1.1.1.1.2)"
precisions="$(recipe_walk 1.3.6.1.4.1.9.9.91.1.1.1.1.3)"
values="$(recipe_walk 1.3.6.1.4.1.9.9.91.1.1.1.1.4)"
statuses="$(recipe_walk 1.3.6.1.4.1.9.9.91.1.1.1.1.5)"

if [[ -z "$types" ]]; then
    echo "none found (no entSensorValueTable row returned by this agent)"
    echo
    recipe_simulated_notice
    exit 0
fi

# Every sensor index whose immediate parent is itself class=module(9),
# grouped by parent, in first-seen order.
parents_seen=""
found_any=0
while IFS=' ' read -r idx _type; do
    [[ -z "$idx" ]] && continue
    parent="$(_lookup "$contained" "$idx")"
    [[ -z "$parent" ]] && continue
    parent_class="$(_lookup "$classes" "$parent")"
    [[ "$parent_class" != "9" ]] && continue
    case " $parents_seen " in
        *" $parent "*) continue ;;
    esac
    parents_seen="$parents_seen $parent"
    found_any=1

    module_name="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.7.$parent")" || module_name="entPhysicalIndex $parent"
    module_model="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.13.$parent")" || module_model="unknown model"
    grandparent="$(_lookup "$contained" "$parent")"
    interface_descr="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.2.$grandparent")" || interface_descr="entPhysicalIndex $grandparent"

    echo "$module_name ($module_model, entPhysicalIndex $parent, on $interface_descr):"

    while IFS=' ' read -r sidx stype; do
        [[ -z "$sidx" ]] && continue
        sparent="$(_lookup "$contained" "$sidx")"
        [[ "$sparent" != "$parent" ]] && continue
        sscale="$(_lookup "$scales" "$sidx")"
        sprecision="$(_lookup "$precisions" "$sidx")"
        svalue="$(_lookup "$values" "$sidx")"
        sstatus="$(_lookup "$statuses" "$sidx")"
        sname="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.7.$sidx")" || sname="entPhysicalIndex $sidx"
        type_label="$(recipe_enum_label CISCO-ENTITY-SENSOR-MIB entSensorType "$stype")"
        status_label="$(recipe_enum_label CISCO-ENTITY-SENSOR-MIB entSensorStatus "$sstatus")"
        actual="$(recipe_sensor_value "$svalue" "$sscale" "$sprecision")"
        if [[ "$stype" -eq 6 ]]; then
            # watts(6): also show milliwatts, the conventional transceiver
            # unit, the same number three decimal places over. Never dBm
            # (decision 27; see the module docstring above).
            milli="$(recipe_sensor_value "$svalue" "$sscale" "$((sprecision - 3))")"
            echo "  $sname: $type_label, $actual W ($milli mW), status $status_label"
        elif [[ "$stype" -eq 8 ]]; then
            echo "  $sname: $type_label, $actual C, status $status_label"
        elif [[ "$stype" -eq 4 ]]; then
            echo "  $sname: $type_label, $actual V, status $status_label"
        elif [[ "$stype" -eq 5 ]]; then
            echo "  $sname: $type_label, $actual A, status $status_label"
        else
            echo "  $sname: $type_label, $actual (raw units), status $status_label"
        fi
    done <<< "$types"
    echo
done <<< "$types"

if [[ "$found_any" -eq 0 ]]; then
    echo "no sensor whose parent is a module(9) entity was found; this agent may report"
    echo "chassis-level sensors only (see reference/oids.csv's entSensorType row)."
    echo
fi

echo "This platform's sensor MIB (CISCO-ENTITY-SENSOR-MIB) defines no decibel-milliwatt"
echo "type: its entSensorType enumeration ends at specialEnum(13) and the string \"dBm\""
echo "appears nowhere in the module (decision 27). Power readings above are in watts"
echo "(and derived milliwatts), never dBm; converting to dBm (10 x log10(power_in_mW))"
echo "is your own arithmetic on that linear value, not something this platform reports."
echo
recipe_simulated_notice
