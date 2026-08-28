#!/usr/bin/env python3
"""Recipe 5: transceiver optics.

Finds the sensors that belong to a transceiver, rather than any sensor on
the box, by walking ENTITY-MIB's own containment tree
(entPhysicalContainedIn) and entPhysicalClass: a sensor(8) entity whose
immediate parent is itself a module(9) entity is a transceiver DOM
reading; a sensor whose parent is the chassis(3) directly (this lab's two
ambient temperature sensors) is not. For each qualifying sensor this
applies the entSensorValue/Scale/Precision arithmetic
(reference/oids.csv's entSensorValue row) rather than printing the raw
integer.

Decision 27 is open: this platform's currently shipped sensor MIB,
CISCO-ENTITY-SENSOR-MIB, has no decibel-milliwatt type at all -- its
entSensorType enumeration ends at specialEnum(13) and the string "dBm"
appears nowhere in the module. This script never prints a dBm figure. A
watts(6) reading is shown in this platform's own base unit (watts) and in
the conventional transceiver unit (milliwatts, the same number shifted
three decimal places); converting further to dBm
(10 x log10(power_in_mW)) is the reader's own arithmetic on that linear
value, not something this MIB reports.

See 05-optics.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib

_CLASS_BASE = "1.3.6.1.2.1.47.1.1.1.1.5"
_CONTAINED_BASE = "1.3.6.1.2.1.47.1.1.1.1.4"
_NAME_BASE = "1.3.6.1.2.1.47.1.1.1.1.7"
_DESCR_BASE = "1.3.6.1.2.1.47.1.1.1.1.2"
_MODEL_BASE = "1.3.6.1.2.1.47.1.1.1.1.13"
_TYPE_BASE = "1.3.6.1.4.1.9.9.91.1.1.1.1.1"
_SCALE_BASE = "1.3.6.1.4.1.9.9.91.1.1.1.1.2"
_PRECISION_BASE = "1.3.6.1.4.1.9.9.91.1.1.1.1.3"
_VALUE_BASE = "1.3.6.1.4.1.9.9.91.1.1.1.1.4"
_STATUS_BASE = "1.3.6.1.4.1.9.9.91.1.1.1.1.5"

MODULE_CLASS = "9"


def _by_index(rows, base: str) -> dict[str, str]:
    return {_recipe_lib.index_of(row, base): row.value for row in rows}


def _name_for(backend, idx: str) -> str:
    name = _recipe_lib.get_value(backend, f"{_NAME_BASE}.{idx}")
    return name if name is not None else f"entPhysicalIndex {idx}"


def main() -> None:
    args = _recipe_lib.parse_args(
        "Transceiver optics: CISCO-ENTITY-SENSOR-MIB readings for sensors contained "
        "in a module, decoded through the value/scale/precision arithmetic. No dBm "
        "(decision 27: this MIB has no such type)."
    )
    backend = _recipe_lib.connect(args)

    print(f"Transceiver optics for {args.agent}")
    print()

    type_rows = _recipe_lib.walk(backend, _TYPE_BASE)
    if not type_rows:
        print("unsupported: agent does not implement CISCO-ENTITY-SENSOR-MIB's entSensorValueTable")
        print()
        print(_recipe_lib.simulated_notice())
        return

    classes = _by_index(_recipe_lib.walk(backend, _CLASS_BASE), _CLASS_BASE)
    contained = _by_index(_recipe_lib.walk(backend, _CONTAINED_BASE), _CONTAINED_BASE)
    scales = _by_index(_recipe_lib.walk(backend, _SCALE_BASE), _SCALE_BASE)
    precisions = _by_index(_recipe_lib.walk(backend, _PRECISION_BASE), _PRECISION_BASE)
    values = _by_index(_recipe_lib.walk(backend, _VALUE_BASE), _VALUE_BASE)
    statuses = _by_index(_recipe_lib.walk(backend, _STATUS_BASE), _STATUS_BASE)
    types = {_recipe_lib.index_of(row, _TYPE_BASE): row.value for row in type_rows}

    parents_seen: list[str] = []
    found_any = False
    for idx in types:
        parent = contained.get(idx)
        if not parent or classes.get(parent) != MODULE_CLASS:
            continue
        if parent in parents_seen:
            continue
        parents_seen.append(parent)
        found_any = True

        module_name = _name_for(backend, parent)
        module_model = _recipe_lib.get_value(backend, f"{_MODEL_BASE}.{parent}") or "unknown model"
        grandparent = contained.get(parent, "")
        interface_descr = (
            _recipe_lib.get_value(backend, f"{_DESCR_BASE}.{grandparent}")
            or f"entPhysicalIndex {grandparent}"
        )

        print(f"{module_name} ({module_model}, entPhysicalIndex {parent}, on {interface_descr}):")

        for sidx, stype in types.items():
            if contained.get(sidx) != parent:
                continue
            sscale = int(scales[sidx])
            sprecision = int(precisions[sidx])
            svalue = int(values[sidx])
            sstatus = statuses[sidx]
            sname = _name_for(backend, sidx)
            type_label = _recipe_lib.enum_label("CISCO-ENTITY-SENSOR-MIB", "entSensorType", stype)
            status_label = _recipe_lib.enum_label(
                "CISCO-ENTITY-SENSOR-MIB", "entSensorStatus", sstatus
            )
            actual = _recipe_lib.sensor_value(svalue, sscale, sprecision)
            stype_i = int(stype)
            if stype_i == 6:
                # watts(6): also show milliwatts, the conventional
                # transceiver unit, the same number three decimal places
                # over. Never dBm (decision 27; see the module docstring
                # above).
                milli = _recipe_lib.sensor_value(svalue, sscale, sprecision - 3)
                print(f"  {sname}: {type_label}, {actual} W ({milli} mW), status {status_label}")
            elif stype_i == 8:
                print(f"  {sname}: {type_label}, {actual} C, status {status_label}")
            elif stype_i == 4:
                print(f"  {sname}: {type_label}, {actual} V, status {status_label}")
            elif stype_i == 5:
                print(f"  {sname}: {type_label}, {actual} A, status {status_label}")
            else:
                print(f"  {sname}: {type_label}, {actual} (raw units), status {status_label}")
        print()

    if not found_any:
        print(
            "no sensor whose parent is a module(9) entity was found; this agent may report"
        )
        print("chassis-level sensors only (see reference/oids.csv's entSensorType row).")
        print()

    print('This platform\'s sensor MIB (CISCO-ENTITY-SENSOR-MIB) defines no decibel-milliwatt')
    print('type: its entSensorType enumeration ends at specialEnum(13) and the string "dBm"')
    print("appears nowhere in the module (decision 27). Power readings above are in watts")
    print("(and derived milliwatts), never dBm; converting to dBm (10 x log10(power_in_mW))")
    print("is your own arithmetic on that linear value, not something this platform reports.")
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
