#!/usr/bin/env python3
"""06-neighbor-discovery.py: what is connected, via both LLDP and CDP.

Usage: 06-neighbor-discovery.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

Two walks, one table each, both joined back to ifIndex, neither the
same way: CISCO-CDP-MIB's cdpCacheTable and LLDP-MIB's lldpRemTable.

cdpCacheIfIndex and cdpCacheDeviceIndex are both objects this
repository's own MIB modules declare not-accessible (decision 47): a
real switch never returns either as a value, because they already exist
in the instance OID itself. cdpCacheTable's own INDEX is
{ cdpCacheIfIndex, cdpCacheDeviceIndex }, so a row's instance suffix is
"IFINDEX.DEVICEINDEX", and cdpCacheIfIndex genuinely is ifIndex already
(the citation table's own note on this row); no translation table is
needed, unlike LLDP below.

lldpLocPortNum is the fourth such object, and LLDP-MIB's own
LldpPortNumber DESCRIPTION states plainly that "a port number has no
mandatory relationship to an InterfaceIndex object", and that on an
802.1D/802.1Q bridge such as this switch, it equals dot1dBasePort
instead. lldpRemTable's INDEX is
{ lldpRemTimeMark, lldpRemLocalPortNum, lldpRemIndex }: the middle
component of each row's three-part instance suffix is that bridge port
number, translated through BRIDGE-MIB's dot1dBasePortIfIndex -- the
same translation 05-mac-address-table.py uses, because it is the same
underlying bridge port numbering, not a coincidence.

Every OID below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
06-neighbor-discovery.sh: tests/test_use_cases_interfaces.sh proves it.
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
OID_CDP_CACHE_ADDRESS = "1.3.6.1.4.1.9.9.23.1.2.1.1.4"
OID_CDP_CACHE_DEVICE_ID = "1.3.6.1.4.1.9.9.23.1.2.1.1.6"
OID_CDP_CACHE_DEVICE_PORT = "1.3.6.1.4.1.9.9.23.1.2.1.1.7"
OID_CDP_CACHE_PLATFORM = "1.3.6.1.4.1.9.9.23.1.2.1.1.8"
OID_LLDP_REM_CHASSIS_ID = "1.0.8802.1.1.2.1.4.1.1.5"
OID_LLDP_REM_PORT_ID = "1.0.8802.1.1.2.1.4.1.1.7"
OID_LLDP_REM_SYS_NAME = "1.0.8802.1.1.2.1.4.1.1.9"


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

    check_arg_order(args.credentials_file, args.agent, "06-neighbor-discovery.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    base_port_ifindex = column(
        backend.walk(OID_DOT1D_BASE_PORT_IF_INDEX), OID_DOT1D_BASE_PORT_IF_INDEX
    )
    cdp_address = column(backend.walk(OID_CDP_CACHE_ADDRESS), OID_CDP_CACHE_ADDRESS)
    cdp_device_id = column(backend.walk(OID_CDP_CACHE_DEVICE_ID), OID_CDP_CACHE_DEVICE_ID)
    cdp_device_port = column(backend.walk(OID_CDP_CACHE_DEVICE_PORT), OID_CDP_CACHE_DEVICE_PORT)
    cdp_platform = column(backend.walk(OID_CDP_CACHE_PLATFORM), OID_CDP_CACHE_PLATFORM)
    lldp_chassis_id = column(backend.walk(OID_LLDP_REM_CHASSIS_ID), OID_LLDP_REM_CHASSIS_ID)
    lldp_port_id = column(backend.walk(OID_LLDP_REM_PORT_ID), OID_LLDP_REM_PORT_ID)
    lldp_sys_name = column(backend.walk(OID_LLDP_REM_SYS_NAME), OID_LLDP_REM_SYS_NAME)

    if not cdp_device_id and not lldp_sys_name:
        print(
            "neighbor-discovery: neither CISCO-CDP-MIB::cdpCacheTable nor "
            f"LLDP-MIB::lldpRemTable returned anything from {args.agent} (unsupported "
            "or unreachable)",
            file=sys.stderr,
        )
        return 1

    print("protocol\tifIndex\tifDescr\tneighborId\tneighborAddress\tneighborPort\tplatform")

    rows: list[tuple[str, str, str, str, str, str, str]] = []
    for suffix, device_id in cdp_device_id.items():
        if_index = suffix.split(".", 1)[0]
        rows.append(
            (
                "cdp",
                if_index,
                descr.get(if_index, ""),
                device_id,
                cdp_address.get(suffix, ""),
                cdp_device_port.get(suffix, ""),
                cdp_platform.get(suffix, ""),
            )
        )
    for suffix, sys_name in lldp_sys_name.items():
        local_port_num = suffix.split(".")[1]
        if_index = base_port_ifindex.get(local_port_num)
        rows.append(
            (
                "lldp",
                if_index if if_index is not None else "unmapped",
                descr.get(if_index, "") if if_index is not None else "",
                sys_name,
                lldp_chassis_id.get(suffix, ""),
                lldp_port_id.get(suffix, ""),
                "",
            )
        )

    def sort_key(row: tuple[str, str, str, str, str, str, str]) -> tuple[str, int]:
        protocol, if_index = row[0], row[1]
        numeric_index = int(if_index) if if_index.isdigit() else -1
        return (protocol, numeric_index)

    for protocol, if_index, if_descr, neighbor_id, neighbor_address, neighbor_port, platform in sorted(
        rows, key=sort_key
    ):
        print(
            f"{protocol}\t{if_index}\t{if_descr}\t{neighbor_id}\t{neighbor_address}\t"
            f"{neighbor_port}\t{platform}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
