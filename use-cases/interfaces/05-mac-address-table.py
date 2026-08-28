#!/usr/bin/env python3
"""05-mac-address-table.py: what is learned where, resolved to real
interfaces.

Usage: 05-mac-address-table.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

One walk of BRIDGE-MIB's dot1dTpFdbTable (RFC 4188). Bridge port is not
ifIndex: dot1dTpFdbPort returns a dot1dBasePort, the bridge's own
internal 1..N port numbering, and this recipe translates every one of
them through dot1dBasePortIfIndex before printing, rather than assuming
the two numbering schemes coincide. The MAC address itself is never
fetched as a value: dot1dTpFdbAddress is indexed by itself (RFC 4188's
own INDEX clause), so the six decimal arcs already sitting in each
row's instance suffix are the address, decoded here exactly the way
docs/03-reading-oids-and-tables.md works the same example by hand: six
fixed-length octets, hex from decimal, colon-joined.

The per-VLAN read technique -- community "public@VLAN" for v2c, an
SNMPv3 context named "vlan-VLAN" for v3 -- is documented by Cisco in
general and would scope this same table to one VLAN's forwarding
database instead of every VLAN's flattened together. It is UNVERIFIED
on this platform and release (decision 15): the command syntax is
confirmed generic, but Cisco's own C9300/17.x-specific confirmation
rests on a community forum thread, not a primary source, and this
repository's own offline lab has no per-VLAN separation to demonstrate
it against even if it were confirmed -- one community, one fixture, no
VLAN-scoped view. What would settle it: a primary Cisco source naming
the C9300 platform explicitly, or running it against real hardware.
This recipe therefore uses the technique that is both confirmed and
demonstrable: the global BRIDGE-MIB walk below.

Every OID below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
05-mac-address-table.sh: tests/test_use_cases_interfaces.sh proves it.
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
OID_DOT1D_BASE_PORT_IF_INDEX = "1.3.6.1.2.1.17.1.4.1.2"
OID_DOT1D_TP_FDB_PORT = "1.3.6.1.2.1.17.4.3.1.2"
OID_DOT1D_TP_FDB_STATUS = "1.3.6.1.2.1.17.4.3.1.3"

# reference/enums.csv: BRIDGE-MIB,dot1dTpFdbStatus
FDB_STATUS_LABELS = {"1": "other", "2": "invalid", "3": "learned", "4": "self", "5": "mgmt"}


def column(rows: list[Row], base_oid: str) -> dict[str, str]:
    prefix = base_oid + "."
    return {row.oid[len(prefix) :]: row.value for row in rows if row.oid.startswith(prefix)}


def mac_from_index_suffix(suffix: str) -> str:
    """The six dot-separated decimal octets dot1dTpFdbAddress's own
    INDEX clause puts in the instance OID (RFC 2578 s7.7's fixed-length
    OCTET STRING rule; worked by hand in docs/03), as six lowercase hex
    octets, colon-joined, matching render_octets."""
    return ":".join(f"{int(octet):02x}" for octet in suffix.split("."))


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

    check_arg_order(args.credentials_file, args.agent, "05-mac-address-table.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    base_port_ifindex = column(
        backend.walk(OID_DOT1D_BASE_PORT_IF_INDEX), OID_DOT1D_BASE_PORT_IF_INDEX
    )
    fdb_port = column(backend.walk(OID_DOT1D_TP_FDB_PORT), OID_DOT1D_TP_FDB_PORT)
    fdb_status = column(backend.walk(OID_DOT1D_TP_FDB_STATUS), OID_DOT1D_TP_FDB_STATUS)

    if not fdb_port:
        print(
            "mac-address-table: BRIDGE-MIB::dot1dTpFdbTable returned nothing from "
            f"{args.agent} (unsupported or unreachable)",
            file=sys.stderr,
        )
        return 1

    print("macAddress\tbridgePort\tifIndex\tifDescr\tstatus")
    rows = []
    for suffix, bridge_port in fdb_port.items():
        mac = mac_from_index_suffix(suffix)
        status_label = FDB_STATUS_LABELS.get(fdb_status.get(suffix, ""), fdb_status.get(suffix, ""))
        if_index = base_port_ifindex.get(bridge_port)
        rows.append(
            (
                mac,
                bridge_port,
                if_index if if_index is not None else "unmapped",
                descr.get(if_index, "") if if_index is not None else "",
                status_label,
            )
        )
    for mac, bridge_port, if_index, if_descr, status_label in sorted(rows, key=lambda r: r[0]):
        print(f"{mac}\t{bridge_port}\t{if_index}\t{if_descr}\t{status_label}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
