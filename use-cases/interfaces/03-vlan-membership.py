#!/usr/bin/env python3
"""03-vlan-membership.py: which access VLAN each port is in.

Usage: 03-vlan-membership.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

One walk of CISCO-VLAN-MEMBERSHIP-MIB's vmMembershipTable, indexed
directly by ifIndex -- no translation table needed, unlike three of
this directory's other five recipes. vmVlan is the access VLAN;
vmVlanType and vmPortStatus are resolved from their integer encoding to
the labels reference/enums.csv gives them. Trunk ports are not
represented in this table at all (the MIB's own description says so);
see 04-trunk-configuration.py for those. The standards-track
alternative, Q-BRIDGE-MIB, is probed first (decision 16) and reported
unsupported rather than silently skipped: it is cited in
reference/oids.csv but this repository's own fixture, matching what
reference/mib-support-notes.md documents about this platform, does not
populate it. Every OID below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
03-vlan-membership.sh: tests/test_use_cases_interfaces.sh proves it.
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
from lib.snmpaudit.mib_support import Support, probe

OID_IF_DESCR = "1.3.6.1.2.1.2.2.1.2"
OID_VM_VLAN_TYPE = "1.3.6.1.4.1.9.9.68.1.2.2.1.1"
OID_VM_VLAN = "1.3.6.1.4.1.9.9.68.1.2.2.1.2"
OID_VM_PORT_STATUS = "1.3.6.1.4.1.9.9.68.1.2.2.1.3"
OID_Q_BRIDGE_VLAN_STATIC_NAME = "1.3.6.1.2.1.17.7.1.4.3.1.1"

# reference/enums.csv: CISCO-VLAN-MEMBERSHIP-MIB,vmVlanType
VLAN_TYPE_LABELS = {"1": "static", "2": "dynamic", "3": "multiVlan"}
# reference/enums.csv: CISCO-VLAN-MEMBERSHIP-MIB,vmPortStatus
PORT_STATUS_LABELS = {"1": "inactive", "2": "active", "3": "shutdown"}


def column(rows: list[Row], base_oid: str) -> dict[str, str]:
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

    check_arg_order(args.credentials_file, args.agent, "03-vlan-membership.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    vlan_type = column(backend.walk(OID_VM_VLAN_TYPE), OID_VM_VLAN_TYPE)
    vlan = column(backend.walk(OID_VM_VLAN), OID_VM_VLAN)
    port_status = column(backend.walk(OID_VM_PORT_STATUS), OID_VM_PORT_STATUS)

    if not vlan:
        print(
            "vlan-membership: CISCO-VLAN-MEMBERSHIP-MIB::vmMembershipTable returned "
            f"nothing from {args.agent} (unsupported or unreachable)",
            file=sys.stderr,
        )
        return 1

    # decision 16: ask the agent, never assume. The instance suffix used
    # here is arbitrary (dot1qVlanStaticName has no fixed scalar
    # instance to probe); any VLAN ID observed to exist would do.
    first_vlan_id = next(iter(vlan.values()))
    qbridge_state = probe(backend, f"{OID_Q_BRIDGE_VLAN_STATIC_NAME}.{first_vlan_id}")
    if qbridge_state is not Support.SUPPORTED:
        print(
            f"vlan-membership: Q-BRIDGE-MIB::dot1qVlanStaticName is "
            f"{qbridge_state.value} on this agent; CISCO-VLAN-MEMBERSHIP-MIB used "
            "instead",
            file=sys.stderr,
        )

    print("ifIndex\tifDescr\tvmVlan\tvmVlanType\tvmPortStatus")
    for if_index in sorted(vlan, key=int):
        vtype_label = VLAN_TYPE_LABELS.get(vlan_type.get(if_index, ""), vlan_type.get(if_index, ""))
        pstatus_label = PORT_STATUS_LABELS.get(
            port_status.get(if_index, ""), port_status.get(if_index, "")
        )
        print(
            f"{if_index}\t{descr.get(if_index, '')}\t{vlan[if_index]}\t"
            f"{vtype_label}\t{pstatus_label}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
