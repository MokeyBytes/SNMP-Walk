#!/usr/bin/env python3
"""01-interface-inventory.py: what ports exist, their names, aliases and
operational state.

Usage: 01-interface-inventory.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

One walk of IF-MIB's ifTable and ifXTable (RFC 2863), joined on ifIndex:
ifDescr (the fixed vendor/type string), ifName (the short CLI-style
name), ifAlias (the operator-set description, the closest thing to a
port label), and both admin and operational status, resolved from their
integer encoding to the label reference/enums.csv gives them. Every OID
below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
01-interface-inventory.sh: tests/test_use_cases_interfaces.sh proves it.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO_ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from _lib import check_arg_order

from lib.snmpaudit.backends import Row
from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit.credentials import load_credentials

OID_IF_DESCR = "1.3.6.1.2.1.2.2.1.2"
OID_IF_ADMIN_STATUS = "1.3.6.1.2.1.2.2.1.7"
OID_IF_OPER_STATUS = "1.3.6.1.2.1.2.2.1.8"
OID_IF_NAME = "1.3.6.1.2.1.31.1.1.1.1"
OID_IF_ALIAS = "1.3.6.1.2.1.31.1.1.1.18"

# reference/enums.csv: IF-MIB,ifAdminStatus / ifOperStatus. Both objects
# share the same three low values; ifOperStatus alone adds 4-7, so one
# table serves either column.
STATUS_LABELS = {
    "1": "up",
    "2": "down",
    "3": "testing",
    "4": "unknown",
    "5": "dormant",
    "6": "notPresent",
    "7": "lowerLayerDown",
}


def status_label(value: str) -> str:
    return STATUS_LABELS.get(value, value)


def column(rows: list[Row], base_oid: str) -> dict[str, str]:
    """A walked column, keyed by its index suffix (the ifIndex here)."""
    prefix = base_oid + "."
    return {row.oid[len(prefix) :]: row.value for row in rows if row.oid.startswith(prefix)}


def build_backend(args: argparse.Namespace):
    creds = load_credentials(args.credentials_file)
    host, _, port_text = args.agent.rpartition(":")
    port = int(port_text)
    if args.backend == "pysnmp":
        return PysnmpBackend(host, port, creds)
    return SubprocessBackend(host, port, creds)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("credentials_file", metavar="CREDENTIALS_FILE")
    parser.add_argument("agent", metavar="AGENT")
    parser.add_argument("--backend", choices=("subprocess", "pysnmp"), default="subprocess")
    args = parser.parse_args(argv)

    check_arg_order(args.credentials_file, args.agent, "01-interface-inventory.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    name = column(backend.walk(OID_IF_NAME), OID_IF_NAME)
    alias = column(backend.walk(OID_IF_ALIAS), OID_IF_ALIAS)
    admin = column(backend.walk(OID_IF_ADMIN_STATUS), OID_IF_ADMIN_STATUS)
    oper = column(backend.walk(OID_IF_OPER_STATUS), OID_IF_OPER_STATUS)

    if not descr:
        print(
            f"interface-inventory: IF-MIB::ifDescr returned nothing from {args.agent} "
            "(unsupported or unreachable)",
            file=sys.stderr,
        )
        return 1

    print("ifIndex\tifDescr\tifName\tifAlias\tadminStatus/operStatus")
    for if_index in sorted(descr, key=int):
        admin_label = status_label(admin.get(if_index, ""))
        oper_label = status_label(oper.get(if_index, ""))
        print(
            "\t".join(
                [
                    if_index,
                    descr[if_index],
                    name.get(if_index, ""),
                    alias.get(if_index, ""),
                    f"{admin_label}/{oper_label}",
                ]
            )
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
