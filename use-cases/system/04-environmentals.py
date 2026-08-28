#!/usr/bin/env python3
"""Recipe 4: environmentals -- power supplies and fans.

Finds power-supply and fan entities the honest way, from ENTITY-MIB's own
entPhysicalClass (powerSupply(6), fan(7); RFC 4133), rather than assuming
an index. Power state comes from CISCO-ENTITY-FRU-CONTROL-MIB's
cefcFRUPowerOperStatus. Fan state is supposed to come from the same MIB's
cefcFanTrayOperStatus, added to reference/oids.csv specifically so this
recipe could try it -- and on this lab it is genuinely unsupported
(decision 16: probe, never assume), so this script reports the fan entity
as present without an operational status, rather than inventing one. It
also probes the legacy CISCO-ENVMON-MIB path, unsupported here too.

See 04-environmentals.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib

from lib.snmpaudit.mib_support import Support, probe

_ENTITY_CLASS_BASE = "1.3.6.1.2.1.47.1.1.1.1.5"
_ENTITY_NAME_BASE = "1.3.6.1.2.1.47.1.1.1.1.7"
_FRU_POWER_BASE = "1.3.6.1.4.1.9.9.117.1.1.2.1.2"
_FAN_TRAY_BASE = "1.3.6.1.4.1.9.9.117.1.4.1.1.1"
_ENVMON_ROOT = "1.3.6.1.4.1.9.9.13"

POWER_SUPPLY_CLASS = "6"
FAN_CLASS = "7"


def _name_for(backend, idx: str) -> str:
    name = _recipe_lib.get_value(backend, f"{_ENTITY_NAME_BASE}.{idx}")
    return name if name is not None else f"entPhysicalIndex {idx}"


def main() -> None:
    args = _recipe_lib.parse_args(
        "Environmentals: power supplies and fans, from ENTITY-MIB plus "
        "CISCO-ENTITY-FRU-CONTROL-MIB."
    )
    backend = _recipe_lib.connect(args)

    print(f"Environmentals for {args.agent}")
    print()

    classes = _recipe_lib.walk(backend, _ENTITY_CLASS_BASE)
    if not classes:
        print("unsupported: agent does not implement entPhysicalTable at all")
        print()
        print(_recipe_lib.simulated_notice())
        return

    class_by_idx = {_recipe_lib.index_of(row, _ENTITY_CLASS_BASE): row.value for row in classes}

    print(
        "Power supplies (ENTITY-MIB entPhysicalClass=powerSupply(6), "
        "CISCO-ENTITY-FRU-CONTROL-MIB cefcFRUPowerOperStatus):"
    )
    power_indices = [idx for idx, cls in class_by_idx.items() if cls == POWER_SUPPLY_CLASS]
    if not power_indices:
        print("  none found (no entPhysicalClass=powerSupply row on this agent)")
    else:
        for idx in power_indices:
            name = _name_for(backend, idx)
            status_raw = _recipe_lib.get_value(backend, f"{_FRU_POWER_BASE}.{idx}")
            if status_raw is None:
                print(
                    f"  {name} (entPhysicalIndex {idx}): unsupported "
                    "(cefcFRUPowerOperStatus not implemented for this entity)"
                )
            else:
                label = _recipe_lib.enum_label(
                    "CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFRUPowerOperStatus", status_raw
                )
                print(f"  {name} (entPhysicalIndex {idx}): {label}")
    print()

    print("Fans (ENTITY-MIB entPhysicalClass=fan(7)):")
    fan_indices = [idx for idx, cls in class_by_idx.items() if cls == FAN_CLASS]
    if not fan_indices:
        print("  none found (no entPhysicalClass=fan row on this agent)")
    else:
        for idx in fan_indices:
            name = _name_for(backend, idx)
            status_raw = _recipe_lib.get_value(backend, f"{_FAN_TRAY_BASE}.{idx}")
            if status_raw is None:
                print(
                    f"  {name} (entPhysicalIndex {idx}): present, but cefcFanTrayOperStatus "
                    "is unsupported on this agent (probe, never assume)"
                )
            else:
                label = _recipe_lib.enum_label(
                    "CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFanTrayOperStatus", status_raw
                )
                print(f"  {name} (entPhysicalIndex {idx}): {label}")
    print()

    print(
        "Legacy path (CISCO-ENVMON-MIB, superseded by CISCO-ENTITY-FRU-CONTROL-MIB / "
        "CISCO-ENTITY-SENSOR-MIB on IOS-XE):"
    )
    envmon_support = probe(backend, f"{_ENVMON_ROOT}.1.3.1.6.1")
    if envmon_support == Support.SUPPORTED:
        print("  supported on this agent, but this recipe reads the paths above instead")
    else:
        print("  unsupported: agent does not implement CISCO-ENVMON-MIB (probe, never assume)")
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
