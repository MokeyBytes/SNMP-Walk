#!/usr/bin/env python3
"""Recipe 1: system identity. What does this device say it is?

Gets the six SNMPv2-MIB system scalars (RFC 3418) and decodes
sysObjectID to a product name using reference/oids.csv's own
CISCO-PRODUCTS-MIB rows, rather than a hardcoded lookup table: this
script cannot print a model name reference/oids.csv doesn't already cite.
See 01-system-identity.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib


def main() -> None:
    args = _recipe_lib.parse_args(
        "System identity: sysDescr, sysObjectID (decoded), sysName, sysContact, "
        "sysLocation, sysServices."
    )
    backend = _recipe_lib.connect(args)

    sys_descr = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.1.0")
    if sys_descr is None:
        raise SystemExit("sysDescr: agent has no such object")
    sys_object_id = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.2.0")
    if sys_object_id is None:
        raise SystemExit("sysObjectID: agent has no such object")
    # get_value returning None only tells us the object was absent; an
    # empty string is a successful fetch, and net-snmp returns exactly
    # that for an unconfigured sysContact/sysLocation on a real switch
    # (the normal state, not an error). "or" folds both a failed fetch and
    # an empty value into "(not set)" here, matching 01-system-identity.sh's
    # explicit emptiness check on the same four scalars: neither language
    # may print one for absence and the other for an empty string.
    sys_name = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.5.0") or "(not set)"
    sys_contact = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.4.0") or "(not set)"
    sys_location = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.6.0") or "(not set)"
    sys_services = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.7.0") or "(not set)"

    decoded = _recipe_lib.decode_sys_object_id(sys_object_id)

    print(f"System identity for {args.agent}")
    print(f"  sysDescr:     {sys_descr}")
    if decoded:
        print(f"  sysObjectID:  {sys_object_id} -> {decoded} (reference/oids.csv)")
    else:
        print(
            f"  sysObjectID:  {sys_object_id} -> no product identity in "
            "reference/oids.csv matches this OID; model unrecognised"
        )
    print(f"  sysName:      {sys_name}")
    print(f"  sysContact:   {sys_contact}")
    print(f"  sysLocation:  {sys_location}")
    print(f"  sysServices:  {sys_services}")
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
