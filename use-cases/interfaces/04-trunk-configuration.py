#!/usr/bin/env python3
"""04-trunk-configuration.py: which ports are trunking, their native VLAN
and allowed list.

Usage: 04-trunk-configuration.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

One walk of CISCO-VTP-MIB's vlanTrunkPortTable. vlanTrunkPortIfIndex,
the table's own INDEX object, is one of the four objects this
repository's own MIB modules declare not-accessible (decision 47): a
real switch never returns it as a value, because the value it would
carry already exists in the instance OID itself. This recipe never
fetches it; it decodes the ifIndex directly from each row's own
instance suffix instead, which on this platform is a single integer,
because vlanTrunkPortIfIndex genuinely equals ifIndex here (confirmed
against the lab's own fixture, not assumed).

vlanTrunkPortVlansEnabled is a 128-octet bitmap, one bit per VLAN
(RFC 2578 s7.7 does not cover this: it is CISCO-VTP-MIB's own
DESCRIPTION, "the first octet specifies VLANs 0 through 7 ... the most
significant bit represents the lowest numbered VLAN"), decoded here bit
by bit rather than printed as an opaque blob. Both backends already
render this OctetString identically (decision 58): render_octets turns
its non-printable bytes into a colon-separated hex string, parsed back
into bytes below.

Every OID below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
04-trunk-configuration.sh: tests/test_use_cases_interfaces.sh proves it.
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
OID_VTP_VLAN_NAME = "1.3.6.1.4.1.9.9.46.1.3.1.1.4"
OID_TRUNK_VLANS_ENABLED = "1.3.6.1.4.1.9.9.46.1.6.1.1.4"
OID_TRUNK_NATIVE_VLAN = "1.3.6.1.4.1.9.9.46.1.6.1.1.5"
OID_TRUNK_DYNAMIC_STATUS = "1.3.6.1.4.1.9.9.46.1.6.1.1.14"

# reference/enums.csv: CISCO-VTP-MIB,vlanTrunkPortDynamicStatus
DYNAMIC_STATUS_LABELS = {"1": "trunking", "2": "notTrunking"}


def column(rows: list[Row], base_oid: str) -> dict[str, str]:
    prefix = base_oid + "."
    return {row.oid[len(prefix) :]: row.value for row in rows if row.oid.startswith(prefix)}


def vlans_enabled_list(rendered: str) -> str:
    """Decode a rendered vlanTrunkPortVlansEnabled value (colon-hex,
    since it is never printable ASCII) into a comma-separated ascending
    VLAN ID list, per CISCO-VTP-MIB's own bit convention (see module
    docstring)."""
    if not rendered:
        return ""
    data = bytes.fromhex(rendered.replace(":", ""))
    vlans = [
        byte_index * 8 + bit
        for byte_index, byte in enumerate(data)
        for bit in range(8)
        if byte & (0x80 >> bit)
    ]
    return ",".join(str(vlan) for vlan in vlans)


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

    check_arg_order(args.credentials_file, args.agent, "04-trunk-configuration.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    dynamic_status = column(backend.walk(OID_TRUNK_DYNAMIC_STATUS), OID_TRUNK_DYNAMIC_STATUS)
    native_vlan = column(backend.walk(OID_TRUNK_NATIVE_VLAN), OID_TRUNK_NATIVE_VLAN)
    vtp_vlan_name_rows = backend.walk(OID_VTP_VLAN_NAME)

    if not dynamic_status:
        print(
            "trunk-configuration: CISCO-VTP-MIB::vlanTrunkPortTable returned nothing "
            f"from {args.agent} (unsupported or unreachable)",
            file=sys.stderr,
        )
        return 1

    # vtpVlanName's instance is "managementDomainIndex.vtpVlanIndex";
    # only the VLAN ID (the part after the last dot) is needed here.
    vtp_name_by_vlan = {row.oid.rsplit(".", 1)[-1]: row.value for row in vtp_vlan_name_rows}

    print("ifIndex\tifDescr\ttrunkStatus\tnativeVlan\tnativeVlanName\tvlansEnabled")
    for if_index in sorted(dynamic_status, key=int):
        status_label = DYNAMIC_STATUS_LABELS.get(
            dynamic_status[if_index], dynamic_status[if_index]
        )
        native = native_vlan.get(if_index, "")
        native_name = vtp_name_by_vlan.get(native, "")
        enabled_row = backend.get(f"{OID_TRUNK_VLANS_ENABLED}.{if_index}")
        enabled = vlans_enabled_list(enabled_row.value if enabled_row is not None else "")
        print(f"{if_index}\t{descr.get(if_index, '')}\t{status_label}\t{native}\t{native_name}\t{enabled}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
