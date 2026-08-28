#!/usr/bin/env python3
"""Generate lab/data/c9300-stack.snmprec, the offline lab's fixture.

Every OID this script writes is looked up by (mib_module, object_name) in
reference/oids.csv. There is no numeric OID literal anywhere below this
line: `cite()` is the only place a numeric OID enters the file, so a typo
here fails loudly at generation time instead of shipping an uncited value
into the fixture the citation checker would otherwise have to catch.

The switch modelled is a two-member Catalyst 9300 stack: member 1 is
"C9300-48P" (active), member 2 is "C9300-48P" (standby). All data is
invented for teaching purposes — no physical switch was queried. See
docs/08-the-offline-lab.md.

Run from anywhere; paths are relative to this file:
    python3 lab/tools/generate_fixture.py
"""

from __future__ import annotations

import csv
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
OIDS_CSV = REPO_ROOT / "reference" / "oids.csv"
OUTPUT_PATH = REPO_ROOT / "lab" / "data" / "c9300-stack.snmprec"


def load_citations() -> dict[tuple[str, str], str]:
    table: dict[tuple[str, str], str] = {}
    with OIDS_CSV.open(newline="", encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            table[(row["mib_module"], row["object_name"])] = row["numeric_oid"]
    return table


CITED = load_citations()

records: list[tuple[str, str, str]] = []
_seen_oids: set[str] = set()

# Objects this generator refuses to answer, because their own defining
# module declares them not-accessible: their value exists only inside the
# instance identifier of the row they index, and a real agent never
# returns them directly (decision 47). entAliasLogicalIndexOrZero was the
# one case this rule used to be applied to by hand; the CDP, LLDP and VTP
# rows below are the same rule, not a special case, and this table is
# where the next one goes too.
NOT_ACCESSIBLE: dict[tuple[str, str], str] = {
    ("ENTITY-MIB", "entAliasLogicalIndexOrZero"): (
        "RFC 4133: not-accessible, forms the entAliasMappingTable index"
    ),
    ("CISCO-VTP-MIB", "vlanTrunkPortIfIndex"): (
        "CISCO-VTP-MIB.my:1870: not-accessible, forms the "
        "vlanTrunkPortTable index"
    ),
    ("CISCO-CDP-MIB", "cdpCacheIfIndex"): (
        "CISCO-CDP-MIB.my:329: not-accessible, forms the cdpCacheTable index"
    ),
    ("CISCO-CDP-MIB", "cdpCacheDeviceIndex"): (
        "CISCO-CDP-MIB.my:343: not-accessible, forms the cdpCacheTable index"
    ),
    ("LLDP-MIB", "lldpLocPortNum"): (
        "LLDP-MIB.my:1121: not-accessible, forms the lldpLocPortTable index"
    ),
}


def cite(module: str, name: str) -> str:
    try:
        return CITED[(module, name)]
    except KeyError as exc:
        raise SystemExit(
            f"fixture generator wants an OID not in reference/oids.csv: "
            f"{module}::{name}"
        ) from exc


def rec(module: str, name: str, instance: str | int | None, tag: str, value: object) -> None:
    """Append one .snmprec line. instance is appended as '.<instance>' to
    the citation table's own OID; None means the citation is already a
    complete instance OID (used for scalars, which callers pass '0')."""
    if (module, name) in NOT_ACCESSIBLE:
        raise SystemExit(
            f"fixture generator refuses to answer a not-accessible object: "
            f"{module}::{name} ({NOT_ACCESSIBLE[(module, name)]}). Its "
            "value lives only in the instance OID of the row it indexes; "
            "decode it from there instead of asking the agent for it."
        )
    base = cite(module, name)
    full = f"{base}.{instance}" if instance not in (None, "") else base
    if full in _seen_oids:
        raise SystemExit(f"duplicate OID in generated fixture: {full}")
    _seen_oids.add(full)
    records.append((full, tag, str(value)))


def mac_hex(mac: str) -> str:
    return "".join(mac.split(":"))


def mac_for(if_index: int) -> str:
    return f"00:1a:6d:aa:bb:{if_index:02x}"


def mac_decimal_arcs(mac: str) -> str:
    return ".".join(str(int(byte, 16)) for byte in mac.split(":"))


def vlan_bitmap_hex(vlan_ids: list[int], octets: int = 128) -> str:
    """A Q-BRIDGE-style 128-octet VLAN bitmap: bit (7 - v % 8) of byte
    v // 8 is set for each VLAN ID present, matching the MSB-first
    convention CISCO-VTP-MIB's vlanTrunkPortVlansEnabled documents."""
    bits = bytearray(octets)
    for vlan in vlan_ids:
        byte_index, bit_index = divmod(vlan, 8)
        bits[byte_index] |= 1 << (7 - bit_index)
    return bits.hex()


# ---------------------------------------------------------------------------
# System group
# ---------------------------------------------------------------------------

SYSDESCR = (
    "Cisco IOS-XE Software, Catalyst 9300 Stack (2 members), "
    "Catalyst L3 Switch Software (CAT9K_IOSXE), Version 17.12.4, "
    "RELEASE SOFTWARE (fc3), Copyright (c) 1986-2025 by Cisco Systems, Inc. "
    "[SIMULATED - snmpsim fixture, not a hardware capture]"
)
rec("SNMPv2-MIB", "sysDescr", 0, "4", SYSDESCR)
rec("SNMPv2-MIB", "sysObjectID", 0, "6", cite("CISCO-PRODUCTS-MIB", "ciscoCat9300FixedSwitchStack"))
rec("SNMPv2-MIB", "sysUpTime", 0, "67", 123456789)  # ~14.3 days since reinit
rec("SNMPv2-MIB", "sysContact", 0, "4", "netops@example.invalid")
rec("SNMPv2-MIB", "sysName", 0, "4", "lab-c9300-stack01")
rec("SNMPv2-MIB", "sysLocation", 0, "4", "Offline lab (simulated, no physical device)")
rec("SNMPv2-MIB", "sysServices", 0, "2", 6)  # layer 2 + layer 3

# ---------------------------------------------------------------------------
# Interfaces
# ---------------------------------------------------------------------------
# ifIndex map:
#   1-8    Gi1/0/1..8   (switch 1 access ports)
#   9-16   Gi2/0/1..8   (switch 2 access ports)
#   17     Te1/1/1      (switch 1 uplink 1)
#   18     Te1/1/2      (switch 1 uplink 2)
#   19     Te2/1/1      (switch 2 uplink 1)
#   20     Te2/1/2      (switch 2 uplink 2)
#   21     Po1          (cross-stack port-channel: Te1/1/1 + Te2/1/1)
#   22     Vlan1        (management SVI)

ETHERNET_CSMACD = 6
L3IPVLAN = 136
IEEE8023AD_LAG = 161

GI_PORTS_SW1 = list(range(1, 9))
GI_PORTS_SW2 = list(range(9, 17))
TE_UPLINKS = {17: ("Te1/1/1", 1), 18: ("Te1/1/2", 1), 19: ("Te2/1/1", 2), 20: ("Te2/1/2", 2)}
PO1 = 21
VLAN1 = 22

IF_ADMIN_UP, IF_ADMIN_DOWN = 1, 2
IF_OPER_UP, IF_OPER_DOWN = 1, 2

# (ifIndex -> (descr, name, admin, oper, alias))
IF_META: dict[int, tuple[str, str, int, int, str]] = {}
for member, base_ports in ((1, GI_PORTS_SW1), (2, GI_PORTS_SW2)):
    for offset, if_index in enumerate(base_ports, start=1):
        descr = f"GigabitEthernet{member}/0/{offset}"
        name = f"Gi{member}/0/{offset}"
        if member == 1 and offset == 8:
            # switch 1's last access port: cabled but nothing connected
            IF_META[if_index] = (descr, name, IF_ADMIN_UP, IF_OPER_DOWN, "")
        elif member == 2 and offset == 8:
            # switch 2's last access port: administratively shut down
            IF_META[if_index] = (descr, name, IF_ADMIN_DOWN, IF_OPER_DOWN, "shutdown - spare")
        else:
            role = "VOICE" if offset in (5, 6, 7) else "DATA"
            IF_META[if_index] = (descr, name, IF_ADMIN_UP, IF_OPER_UP, f"{role} - access")

for if_index, (short, member) in TE_UPLINKS.items():
    descr = short.replace("Te", "TenGigabitEthernet")
    peer = "core-sw1.example.invalid" if member == 1 else "core-sw2.example.invalid"
    IF_META[if_index] = (descr, short, IF_ADMIN_UP, IF_OPER_UP, f"UPLINK to {peer}")

IF_META[PO1] = ("Port-channel1", "Po1", IF_ADMIN_UP, IF_OPER_UP, "cross-stack uplink bundle")
IF_META[VLAN1] = ("Vlan1", "Vl1", IF_ADMIN_UP, IF_OPER_UP, "management SVI")

PHYSICAL_IF_INDEXES = sorted(set(GI_PORTS_SW1) | set(GI_PORTS_SW2) | set(TE_UPLINKS))

for if_index in sorted(IF_META):
    descr, name, admin, oper, alias = IF_META[if_index]
    is_uplink = if_index in TE_UPLINKS
    is_logical = if_index in (PO1, VLAN1)

    rec("IF-MIB", "ifIndex", if_index, "2", if_index)
    rec("IF-MIB", "ifDescr", if_index, "4", descr)
    if if_index == VLAN1:
        if_type = L3IPVLAN
    elif if_index == PO1:
        if_type = IEEE8023AD_LAG
    else:
        if_type = ETHERNET_CSMACD
    rec("IF-MIB", "ifType", if_index, "2", if_type)
    rec("IF-MIB", "ifMtu", if_index, "2", 1500)

    if is_uplink or if_index == PO1:
        # above ~4.3 Gbps ifSpeed saturates; ifHighSpeed carries the real value
        rec("IF-MIB", "ifSpeed", if_index, "66", 4294967295)
        high_speed = 20000 if if_index == PO1 else 10000
    else:
        rec("IF-MIB", "ifSpeed", if_index, "66", 1000000000)
        high_speed = 1000
    rec("IF-MIB", "ifHighSpeed", if_index, "66", high_speed)

    mac_source = 17 if if_index == PO1 else (0 if if_index == VLAN1 else if_index)
    rec("IF-MIB", "ifPhysAddress", if_index, "4x", mac_hex(mac_for(mac_source)))
    rec("IF-MIB", "ifAdminStatus", if_index, "2", admin)
    rec("IF-MIB", "ifOperStatus", if_index, "2", oper)
    rec("IF-MIB", "ifLastChange", if_index, "67", 4500 * if_index)

    # ifInOctets/ifOutOctets and ifHCInOctets/ifHCOutOctets are the same
    # counter at two widths (Counter32 and Counter64), so the 32-bit value
    # must be the 64-bit value's low 32 bits, not an independently chosen
    # number. hc_in_octets/hc_out_octets are the authoritative traffic
    # figures; in_octets/out_octets are derived from them.
    hc_in_octets = 12_345_678_900 + if_index * 987_654_321
    hc_out_octets = 9_876_543_210 + if_index * 123_456_789
    in_octets = hc_in_octets % 2**32
    out_octets = hc_out_octets % 2**32
    rec("IF-MIB", "ifInOctets", if_index, "65", in_octets)
    in_discards = 12 if if_index == 3 else 0
    in_errors = 47 if if_index == 3 else 0
    out_discards = 0
    out_errors = 3 if if_index == 3 else 0
    rec("IF-MIB", "ifInDiscards", if_index, "65", in_discards)
    rec("IF-MIB", "ifInErrors", if_index, "65", in_errors)
    rec("IF-MIB", "ifOutOctets", if_index, "65", out_octets)
    rec("IF-MIB", "ifOutDiscards", if_index, "65", out_discards)
    rec("IF-MIB", "ifOutErrors", if_index, "65", out_errors)

    # ifXTable
    rec("IF-MIB", "ifName", if_index, "4", name)
    rec("IF-MIB", "ifHCInOctets", if_index, "70", hc_in_octets)
    rec("IF-MIB", "ifHCOutOctets", if_index, "70", hc_out_octets)
    rec("IF-MIB", "ifConnectorPresent", if_index, "2", 2 if is_logical else 1)
    rec("IF-MIB", "ifAlias", if_index, "4", alias)

# EtherLike-MIB: physical Ethernet ports only (dot3StatsIndex == ifIndex)
for if_index in PHYSICAL_IF_INDEXES:
    rec("EtherLike-MIB", "dot3StatsIndex", if_index, "2", if_index)
    is_mismatch_port = if_index == 3  # Gi1/0/3: the duplex-mismatch story
    rec("EtherLike-MIB", "dot3StatsAlignmentErrors", if_index, "65", 6 if is_mismatch_port else 0)
    rec("EtherLike-MIB", "dot3StatsFCSErrors", if_index, "65", 41 if is_mismatch_port else 0)
    rec("EtherLike-MIB", "dot3StatsLateCollisions", if_index, "65", 118 if is_mismatch_port else 0)
    rec("EtherLike-MIB", "dot3StatsExcessiveCollisions", if_index, "65", 0)
    rec("EtherLike-MIB", "dot3StatsCarrierSenseErrors", if_index, "65", 0)
    rec("EtherLike-MIB", "dot3StatsFrameTooLongs", if_index, "65", 0)
    rec("EtherLike-MIB", "dot3StatsInternalMacReceiveErrors", if_index, "65", 0)
    rec("EtherLike-MIB", "dot3StatsDuplexStatus", if_index, "2", 2 if is_mismatch_port else 3)

# ---------------------------------------------------------------------------
# BRIDGE-MIB: bridge port <-> ifIndex, and a handful of learned MACs
# ---------------------------------------------------------------------------
# Deliberately irregular: bridge ports are assigned in the order each
# member's local ports registered with the bridge, not by ifIndex, and
# member 2 registered before member 1 in this boot. Te1/1/1 and Te2/1/1
# (the two uplinks carrying a live neighbour, below) keep the ifIndex+100
# numbering from an earlier fixture revision; the secondary uplinks and the
# port-channel were bridge-ported afterwards, in a separate block, once
# their LACP bundle came up. No single additive constant recovers ifIndex
# from bridge port across the whole table, unlike a fixture that offsets
# every row by the same amount, which a script could reproduce with
# arithmetic instead of walking dot1dBasePortIfIndex.
BRIDGE_PORT_OF_IFINDEX: dict[int, int] = {}
for offset, if_index in enumerate(GI_PORTS_SW2):
    BRIDGE_PORT_OF_IFINDEX[if_index] = 101 + offset
for offset, if_index in enumerate(GI_PORTS_SW1):
    BRIDGE_PORT_OF_IFINDEX[if_index] = 109 + offset
BRIDGE_PORT_OF_IFINDEX[17] = 117  # Te1/1/1
BRIDGE_PORT_OF_IFINDEX[19] = 119  # Te2/1/1
BRIDGE_PORT_OF_IFINDEX[18] = 217  # Te1/1/2
BRIDGE_PORT_OF_IFINDEX[20] = 218  # Te2/1/2
BRIDGE_PORT_OF_IFINDEX[PO1] = 301

BRIDGE_PORT_IF_INDEXES = PHYSICAL_IF_INDEXES + [PO1]
for if_index in BRIDGE_PORT_IF_INDEXES:
    rec("BRIDGE-MIB", "dot1dBasePortIfIndex", BRIDGE_PORT_OF_IFINDEX[if_index], "2", if_index)

FDB_ENTRIES = [
    ("aa:bb:cc:00:00:01", BRIDGE_PORT_OF_IFINDEX[1], 3),  # learned on Gi1/0/1
    ("aa:bb:cc:00:00:02", BRIDGE_PORT_OF_IFINDEX[5], 3),  # learned on Gi1/0/5
    ("aa:bb:cc:00:00:03", BRIDGE_PORT_OF_IFINDEX[9], 3),  # learned on Gi2/0/1
    ("aa:bb:cc:00:00:04", BRIDGE_PORT_OF_IFINDEX[17], 3),  # learned via the Te1/1/1 uplink
    ("00:1a:6d:aa:bb:00", 0, 4),  # self: the switch's own base MAC
]
for mac, bridge_port, status in FDB_ENTRIES:
    arcs = mac_decimal_arcs(mac)
    # dot1dTpFdbAddress is read-only (RFC 4188), unlike the not-accessible
    # index columns above: a real agent does return it, so the fixture
    # does too, even though the MAC is also the row's own index.
    rec("BRIDGE-MIB", "dot1dTpFdbAddress", arcs, "4x", mac_hex(mac))
    rec("BRIDGE-MIB", "dot1dTpFdbPort", arcs, "2", bridge_port)
    rec("BRIDGE-MIB", "dot1dTpFdbStatus", arcs, "2", status)

# ---------------------------------------------------------------------------
# CISCO-VLAN-MEMBERSHIP-MIB: access ports; CISCO-VTP-MIB: VLANs + trunks
# ---------------------------------------------------------------------------

VLAN_OF_ACCESS_PORT: dict[int, int] = {}
for member, base_ports in ((1, GI_PORTS_SW1), (2, GI_PORTS_SW2)):
    for offset, if_index in enumerate(base_ports, start=1):
        if offset in (5, 6, 7):
            VLAN_OF_ACCESS_PORT[if_index] = 20
        else:
            VLAN_OF_ACCESS_PORT[if_index] = 10

for if_index, vlan in VLAN_OF_ACCESS_PORT.items():
    _, _, admin, _oper, _alias = IF_META[if_index]
    port_status = 3 if admin == IF_ADMIN_DOWN else 2  # shutdown(3) / active(2)
    rec("CISCO-VLAN-MEMBERSHIP-MIB", "vmVlanType", if_index, "2", 1)  # static
    rec("CISCO-VLAN-MEMBERSHIP-MIB", "vmVlan", if_index, "2", vlan)
    rec("CISCO-VLAN-MEMBERSHIP-MIB", "vmPortStatus", if_index, "2", port_status)

MGMT_DOMAIN = 1
VLANS = {1: "default", 10: "DATA", 20: "VOICE", 99: "MGMT-NATIVE"}
VTP_VLAN_TYPE_ETHERNET = 1  # not in reference/enums.csv; standard CISCO-VTP-MIB
# value, documented in the module itself, not independently re-verified
# for this effort — see the Builder's report.
for vlan_id, vlan_name in VLANS.items():
    idx = f"{MGMT_DOMAIN}.{vlan_id}"
    rec("CISCO-VTP-MIB", "vtpVlanState", idx, "2", 1)  # operational
    rec("CISCO-VTP-MIB", "vtpVlanType", idx, "2", VTP_VLAN_TYPE_ETHERNET)
    rec("CISCO-VTP-MIB", "vtpVlanName", idx, "4", vlan_name)

TRUNK_IF_INDEXES = list(TE_UPLINKS) + [PO1]
TRUNK_VLANS_ENABLED = vlan_bitmap_hex([1, 10, 20, 99])
for if_index in TRUNK_IF_INDEXES:
    # vlanTrunkPortIfIndex itself is not-accessible (see NOT_ACCESSIBLE):
    # it is this table's index, so the ifIndex it names is only ever
    # recoverable from the instance OID, not from a GET on the column.
    rec("CISCO-VTP-MIB", "vlanTrunkPortVlansEnabled", if_index, "4x", TRUNK_VLANS_ENABLED)
    rec("CISCO-VTP-MIB", "vlanTrunkPortNativeVlan", if_index, "2", 99)
    rec("CISCO-VTP-MIB", "vlanTrunkPortDynamicStatus", if_index, "2", 1)  # trunking

# ---------------------------------------------------------------------------
# ENTITY-MIB: containment tree, two chassis, modules, PSUs, fans, optics
# ---------------------------------------------------------------------------

STACK = 11
CONTAINER = 5
CHASSIS = 3
MODULE = 9
POWER_SUPPLY = 6
FAN = 7
SENSOR = 8
PORT = 10

TRUE, FALSE = 1, 2


class Entity:
    def __init__(
        self,
        index: int,
        contained_in: int,
        entity_class: int,
        rel_pos: int,
        name: str,
        descr: str = "",
        hw_rev: str = "",
        fw_rev: str = "",
        sw_rev: str = "",
        serial: str = "",
        mfg: str = "",
        model: str = "",
        alias: str = "",
        asset_id: str = "",
        is_fru: int = FALSE,
    ) -> None:
        self.index = index
        self.contained_in = contained_in
        self.entity_class = entity_class
        self.rel_pos = rel_pos
        self.name = name
        self.descr = descr or name
        self.hw_rev = hw_rev
        self.fw_rev = fw_rev
        self.sw_rev = sw_rev
        self.serial = serial
        self.mfg = mfg
        self.model = model
        self.alias = alias
        self.asset_id = asset_id
        self.is_fru = is_fru


entities: list[Entity] = []


def add_entity(**kwargs) -> Entity:
    entity = Entity(**kwargs)
    entities.append(entity)
    return entity


# The stack super-container. RFC 4133: "a chassis may only be contained
# within a stack", and stack(11) is "intended to group together multiple
# chassis entities" — the two chassis below are its only children, and it
# is the containment tree's single root.
stack_root = add_entity(
    index=1,
    contained_in=0,
    entity_class=STACK,
    rel_pos=0,
    name="Stack",
    descr="Cisco Catalyst 9300 stack (simulated)",
    is_fru=FALSE,
)

# Switch 1 (active, stack member 1)
chassis1 = add_entity(
    index=1000,
    contained_in=stack_root.index,
    entity_class=CHASSIS,
    rel_pos=1,
    name="Switch 1",
    descr="Cisco Catalyst 9300-48P Switch (simulated)",
    sw_rev="17.12.4",
    serial="FCW2140L0GH",
    mfg="Cisco Systems, Inc.",
    model="C9300-48P",
    is_fru=FALSE,
)
module1 = add_entity(
    index=1001,
    contained_in=1000,
    entity_class=MODULE,
    rel_pos=1,
    name="Switch 1 Fixed Module 1",
    hw_rev="A0",
    mfg="Cisco Systems, Inc.",
    model="C9300-48P",
    is_fru=FALSE,
)
# PSU and fan bays: RFC 4133 says "all removable physical entities should
# be modeled within a container entity", so each FRU sits inside a
# container(5) row rather than directly under the chassis.
psu_bay1 = add_entity(
    index=1005,
    contained_in=1000,
    entity_class=CONTAINER,
    rel_pos=2,
    name="Switch 1 Power Supply Bay A",
    is_fru=FALSE,
)
fan_bay1 = add_entity(
    index=1006,
    contained_in=1000,
    entity_class=CONTAINER,
    rel_pos=3,
    name="Switch 1 Fan Bay",
    is_fru=FALSE,
)
psu1 = add_entity(
    index=1010,
    contained_in=psu_bay1.index,
    entity_class=POWER_SUPPLY,
    rel_pos=1,
    name="Switch 1 Power Supply A",
    serial="LIT21400001",
    mfg="Cisco Systems, Inc.",
    model="PWR-C1-715WAC",
    is_fru=TRUE,
)
fan1 = add_entity(
    index=1020,
    contained_in=fan_bay1.index,
    entity_class=FAN,
    rel_pos=1,
    name="Switch 1 Fan Tray",
    mfg="Cisco Systems, Inc.",
    model="C9300-FAN-T2",
    is_fru=TRUE,
)
temp_sensor1 = add_entity(
    index=10001,
    contained_in=1000,
    entity_class=SENSOR,
    rel_pos=4,
    name="Switch 1 Chassis Temp Sensor",
    is_fru=FALSE,
)

# Switch 2 (standby, stack member 2)
chassis2 = add_entity(
    index=2000,
    contained_in=stack_root.index,
    entity_class=CHASSIS,
    rel_pos=2,
    name="Switch 2",
    descr="Cisco Catalyst 9300-48P Switch (simulated)",
    sw_rev="17.12.4",
    serial="FCW2140L0GJ",
    mfg="Cisco Systems, Inc.",
    model="C9300-48P",
    is_fru=FALSE,
)
module2 = add_entity(
    index=2001,
    contained_in=2000,
    entity_class=MODULE,
    rel_pos=1,
    name="Switch 2 Fixed Module 1",
    hw_rev="A0",
    mfg="Cisco Systems, Inc.",
    model="C9300-48P",
    is_fru=FALSE,
)
psu_bay2 = add_entity(
    index=2005,
    contained_in=2000,
    entity_class=CONTAINER,
    rel_pos=2,
    name="Switch 2 Power Supply Bay A",
    is_fru=FALSE,
)
fan_bay2 = add_entity(
    index=2006,
    contained_in=2000,
    entity_class=CONTAINER,
    rel_pos=3,
    name="Switch 2 Fan Bay",
    is_fru=FALSE,
)
psu2 = add_entity(
    index=2010,
    contained_in=psu_bay2.index,
    entity_class=POWER_SUPPLY,
    rel_pos=1,
    name="Switch 2 Power Supply A",
    serial="LIT21400002",
    mfg="Cisco Systems, Inc.",
    model="PWR-C1-715WAC",
    is_fru=TRUE,
)
fan2 = add_entity(
    index=2020,
    contained_in=fan_bay2.index,
    entity_class=FAN,
    rel_pos=1,
    name="Switch 2 Fan Tray",
    mfg="Cisco Systems, Inc.",
    model="C9300-FAN-T2",
    is_fru=TRUE,
)
temp_sensor2 = add_entity(
    index=20001,
    contained_in=2000,
    entity_class=SENSOR,
    rel_pos=4,
    name="Switch 2 Chassis Temp Sensor",
    is_fru=FALSE,
)

# Physical ports, one entPhysicalTable row per port, contained in that
# switch's module. entPhysicalIndex scheme: 1<member><port two-digit>,
# e.g. 1101 = switch 1 port 1 (Gi1/0/1); 1109/1110 = the two Te uplinks.
PORT_ENTITY_INDEX: dict[int, int] = {}  # ifIndex -> entPhysicalIndex
for member, base_ports, module_entity in ((1, GI_PORTS_SW1, module1), (2, GI_PORTS_SW2, module2)):
    for offset, if_index in enumerate(base_ports, start=1):
        entity_index = member * 1000 + 100 + offset
        add_entity(
            index=entity_index,
            contained_in=module_entity.index,
            entity_class=PORT,
            rel_pos=offset,
            name=IF_META[if_index][1],
            descr=IF_META[if_index][0],
            is_fru=FALSE,
        )
        PORT_ENTITY_INDEX[if_index] = entity_index

for if_index, (short, member) in TE_UPLINKS.items():
    offset = 9 if short.endswith("1") else 10
    entity_index = member * 1000 + 100 + offset
    module_entity = module1 if member == 1 else module2
    add_entity(
        index=entity_index,
        contained_in=module_entity.index,
        entity_class=PORT,
        rel_pos=offset,
        name=short,
        descr=IF_META[if_index][0],
        is_fru=FALSE,
    )
    PORT_ENTITY_INDEX[if_index] = entity_index

# Transceivers: one per switch, on that switch's first uplink port.
TRANSCEIVER_HOST_IF_INDEX = {1: 17, 2: 19}  # Te1/1/1, Te2/1/1
transceiver_entity: dict[int, int] = {}  # member -> entPhysicalIndex
optic_sensor_entity: dict[int, dict[str, int]] = {}  # member -> {kind: entPhysicalIndex}
for member, host_if_index in TRANSCEIVER_HOST_IF_INDEX.items():
    host_entity_index = PORT_ENTITY_INDEX[host_if_index]
    transceiver_index = host_entity_index * 10 + 1
    short_name = IF_META[host_if_index][1]
    add_entity(
        index=transceiver_index,
        contained_in=host_entity_index,
        # module(9), not other(1): an SFP+ is a removable self-contained
        # sub-system, exactly what module(9) names, not a class that
        # matches none of the supported values.
        entity_class=MODULE,
        rel_pos=1,
        name=f"{short_name} SFP+ Module",
        descr="10GBASE-SR SFP+ transceiver (simulated)",
        serial=f"AVA2140{member:02d}01",
        mfg="Cisco Systems, Inc.",
        model="SFP-10G-SR",
        is_fru=TRUE,
    )
    transceiver_entity[member] = transceiver_index

    sensors = {}
    for offset, kind in enumerate(("rx_power", "tx_power", "voltage", "bias_current", "temperature"), start=1):
        sensor_index = transceiver_index * 10 + offset
        add_entity(
            index=sensor_index,
            contained_in=transceiver_index,
            entity_class=SENSOR,
            rel_pos=offset,
            name=f"{short_name} {kind.replace('_', ' ')}",
            is_fru=FALSE,
        )
        sensors[kind] = sensor_index
    optic_sensor_entity[member] = sensors

for entity in entities:
    idx = entity.index
    rec("ENTITY-MIB", "entPhysicalDescr", idx, "4", entity.descr)
    rec("ENTITY-MIB", "entPhysicalContainedIn", idx, "2", entity.contained_in)
    rec("ENTITY-MIB", "entPhysicalClass", idx, "2", entity.entity_class)
    rec("ENTITY-MIB", "entPhysicalParentRelPos", idx, "2", entity.rel_pos)
    rec("ENTITY-MIB", "entPhysicalName", idx, "4", entity.name)
    rec("ENTITY-MIB", "entPhysicalHardwareRev", idx, "4", entity.hw_rev)
    rec("ENTITY-MIB", "entPhysicalFirmwareRev", idx, "4", entity.fw_rev)
    rec("ENTITY-MIB", "entPhysicalSoftwareRev", idx, "4", entity.sw_rev)
    rec("ENTITY-MIB", "entPhysicalSerialNum", idx, "4", entity.serial)
    rec("ENTITY-MIB", "entPhysicalMfgName", idx, "4", entity.mfg)
    rec("ENTITY-MIB", "entPhysicalModelName", idx, "4", entity.model)
    rec("ENTITY-MIB", "entPhysicalAlias", idx, "4", entity.alias)
    rec("ENTITY-MIB", "entPhysicalAssetID", idx, "4", entity.asset_id)
    rec("ENTITY-MIB", "entPhysicalIsFRU", idx, "2", entity.is_fru)

# entAliasMappingIdentifier: only physical ports have a logical ifIndex.
# entAliasLogicalIndexOrZero, its index component, is in NOT_ACCESSIBLE
# and is therefore never emitted.
for if_index, entity_index in PORT_ENTITY_INDEX.items():
    if_index_oid = f"{cite('IF-MIB', 'ifIndex')}.{if_index}"
    rec("ENTITY-MIB", "entAliasMappingIdentifier", f"{entity_index}.0", "6", if_index_oid)

# ---------------------------------------------------------------------------
# CISCO-ENTITY-SENSOR-MIB: chassis temperature + transceiver optics
# ---------------------------------------------------------------------------
# entSensorType has no decibel-milliwatt value (decision 27): its
# enumeration ends at specialEnum(13). Optical power here is reported as
# watts(6), scaled to milliwatts, i.e. the linear reading a real agent
# would return — never a dBm value the MIB does not define. Converting to
# dBm, if a reader wants it, is 10*log10(milliwatts) and belongs in the
# audit script, not in this fixture.

SENSOR_OK = 1

CELSIUS, VOLTS_DC, AMPERES, WATTS = 8, 4, 5, 6
SCALE_UNITS, SCALE_MILLI = 9, 8


def sensor_rows(entity_index: int, sensor_type: int, scale: int, precision: int, value: int) -> None:
    rec("CISCO-ENTITY-SENSOR-MIB", "entSensorType", entity_index, "2", sensor_type)
    rec("CISCO-ENTITY-SENSOR-MIB", "entSensorScale", entity_index, "2", scale)
    rec("CISCO-ENTITY-SENSOR-MIB", "entSensorPrecision", entity_index, "2", precision)
    rec("CISCO-ENTITY-SENSOR-MIB", "entSensorValue", entity_index, "2", value)
    rec("CISCO-ENTITY-SENSOR-MIB", "entSensorStatus", entity_index, "2", SENSOR_OK)


sensor_rows(temp_sensor1.index, CELSIUS, SCALE_UNITS, 0, 42)
sensor_rows(temp_sensor2.index, CELSIUS, SCALE_UNITS, 0, 44)

OPTIC_READINGS = {
    # (type, scale, precision, raw) -> actual = raw * 10**scale_exp * 10**-precision
    1: {
        "rx_power": (WATTS, SCALE_MILLI, 2, 40),  # 0.40 mW
        "tx_power": (WATTS, SCALE_MILLI, 2, 63),  # 0.63 mW
        "voltage": (VOLTS_DC, SCALE_UNITS, 2, 330),  # 3.30 V
        "bias_current": (AMPERES, SCALE_MILLI, 2, 3000),  # 0.03 A
        "temperature": (CELSIUS, SCALE_UNITS, 1, 345),  # 34.5 C
    },
    2: {
        "rx_power": (WATTS, SCALE_MILLI, 2, 35),  # 0.35 mW
        "tx_power": (WATTS, SCALE_MILLI, 2, 60),  # 0.60 mW
        "voltage": (VOLTS_DC, SCALE_UNITS, 2, 329),  # 3.29 V
        "bias_current": (AMPERES, SCALE_MILLI, 2, 2950),  # 0.0295 A
        "temperature": (CELSIUS, SCALE_UNITS, 1, 361),  # 36.1 C
    },
}
for member, sensors in optic_sensor_entity.items():
    for kind, entity_index in sensors.items():
        sensor_type, scale, precision, value = OPTIC_READINGS[member][kind]
        sensor_rows(entity_index, sensor_type, scale, precision, value)

# ---------------------------------------------------------------------------
# CISCO-STACKWISE-MIB: stack membership, keyed by chassis entPhysicalIndex
# ---------------------------------------------------------------------------

STACKWISE_MASTER, STACKWISE_STANDBY = 1, 4
STACKWISE_READY = 4

rec("CISCO-STACKWISE-MIB", "cswSwitchNumCurrent", chassis1.index, "2", 1)
rec("CISCO-STACKWISE-MIB", "cswSwitchRole", chassis1.index, "2", STACKWISE_MASTER)
rec("CISCO-STACKWISE-MIB", "cswSwitchSwPriority", chassis1.index, "2", 15)
rec("CISCO-STACKWISE-MIB", "cswSwitchState", chassis1.index, "2", STACKWISE_READY)
rec("CISCO-STACKWISE-MIB", "cswSwitchMacAddress", chassis1.index, "4x", mac_hex(mac_for(0)))

rec("CISCO-STACKWISE-MIB", "cswSwitchNumCurrent", chassis2.index, "2", 2)
rec("CISCO-STACKWISE-MIB", "cswSwitchRole", chassis2.index, "2", STACKWISE_STANDBY)
rec("CISCO-STACKWISE-MIB", "cswSwitchSwPriority", chassis2.index, "2", 14)
rec("CISCO-STACKWISE-MIB", "cswSwitchState", chassis2.index, "2", STACKWISE_READY)
rec("CISCO-STACKWISE-MIB", "cswSwitchMacAddress", chassis2.index, "4x", mac_hex("00:1a:6d:aa:cc:00"))

# ---------------------------------------------------------------------------
# CISCO-ENTITY-FRU-CONTROL-MIB: PSU and module operational state
# ---------------------------------------------------------------------------

CEFC_FRU_ON = 2
CEFC_MODULE_OK = 2

rec("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFRUPowerOperStatus", psu1.index, "2", CEFC_FRU_ON)
rec("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFRUPowerOperStatus", psu2.index, "2", CEFC_FRU_ON)
rec("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcModuleOperStatus", module1.index, "2", CEFC_MODULE_OK)
rec("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcModuleOperStatus", module2.index, "2", CEFC_MODULE_OK)

# ---------------------------------------------------------------------------
# POWER-ETHERNET-MIB + CISCO-POWER-ETHERNET-EXT-MIB
# ---------------------------------------------------------------------------
# group = stack member number; port = a PSE-group-local port number that
# does NOT track physical position (below). The two groups are also
# different sizes: member 1's PSE group has no row for Gi1/0/3 (the same
# port already carrying the planted duplex mismatch — a module fault
# plausibly costs a port both), and member 2's has no rows for Gi2/0/7 or
# Gi2/0/8. Documented as an empirical, not specified, correspondence — see
# docs/08-the-offline-lab.md. Neither the group size nor a fixed offset
# recovers ifIndex from (group, port); only cpeExtPsePortEntPhyIndex ->
# entAliasMappingIdentifier does.

POE_DELIVERING, POE_SEARCHING = 3, 2
POE_LOW_PRIORITY = 3
POE_ADMIN_ENABLED = TRUE

# port -> (admin, detection, allocated_mw, consumption_mw)
POE_PROFILE_SW1 = {
    1: (POE_ADMIN_ENABLED, POE_DELIVERING, 15400, 8200),
    2: (POE_ADMIN_ENABLED, POE_DELIVERING, 4500, 3900),
    3: (POE_ADMIN_ENABLED, POE_SEARCHING, 0, 0),
    4: (POE_ADMIN_ENABLED, POE_DELIVERING, 30000, 25700),
    5: (POE_ADMIN_ENABLED, POE_SEARCHING, 0, 0),
    6: (POE_ADMIN_ENABLED, POE_DELIVERING, 7000, 6100),
    7: (POE_ADMIN_ENABLED, POE_SEARCHING, 0, 0),  # unused, cabled
}
# PSE-group-local port -> ifIndex. Skips Gi1/0/3 (no PoE hardware on that
# port); every other port keeps its physical order, so port 1 stays ifIndex
# 1 but every later port is one ahead of what (group-1)*8+port would guess.
POE_IFINDEX_SW1 = {1: 1, 2: 2, 3: 4, 4: 5, 5: 6, 6: 7, 7: 8}

POE_PROFILE_SW2 = {
    1: (POE_ADMIN_ENABLED, POE_DELIVERING, 4500, 3800),
    2: (POE_ADMIN_ENABLED, POE_DELIVERING, 15400, 8100),
    3: (POE_ADMIN_ENABLED, POE_DELIVERING, 7000, 5900),
    4: (POE_ADMIN_ENABLED, POE_SEARCHING, 0, 0),
    5: (POE_ADMIN_ENABLED, POE_DELIVERING, 4500, 4000),
    6: (POE_ADMIN_ENABLED, POE_SEARCHING, 0, 0),
}
# PSE-group-local port -> ifIndex. Six ports, not eight (Gi2/0/7 and
# Gi2/0/8 have no PoE hardware), and ports 1/2 and 3/4 and 5/6 are swapped
# against physical order, so no port in this group sits where
# (group-1)*8+port would place it.
POE_IFINDEX_SW2 = {1: 10, 2: 9, 3: 12, 4: 11, 5: 14, 6: 13}

for group, profile, poe_ifindex in (
    (1, POE_PROFILE_SW1, POE_IFINDEX_SW1),
    (2, POE_PROFILE_SW2, POE_IFINDEX_SW2),
):
    for port, (admin, detection, allocated, consumption) in profile.items():
        idx = f"{group}.{port}"
        rec("POWER-ETHERNET-MIB", "pethPsePortAdminEnable", idx, "2", admin)
        rec("POWER-ETHERNET-MIB", "pethPsePortDetectionStatus", idx, "2", detection)
        rec("POWER-ETHERNET-MIB", "pethPsePortPowerPriority", idx, "2", POE_LOW_PRIORITY)
        entity_index = PORT_ENTITY_INDEX[poe_ifindex[port]]
        rec("CISCO-POWER-ETHERNET-EXT-MIB", "cpeExtPsePortPwrAllocated", idx, "66", allocated)
        rec("CISCO-POWER-ETHERNET-EXT-MIB", "cpeExtPsePortPwrConsumption", idx, "66", consumption)
        rec("CISCO-POWER-ETHERNET-EXT-MIB", "cpeExtPsePortEntPhyIndex", idx, "2", entity_index)
        rec("CISCO-POWER-ETHERNET-EXT-MIB", "cpeExtPsePortPolicingCapable", idx, "2", TRUE)

PSE_ON = 1
rec("POWER-ETHERNET-MIB", "pethMainPsePower", 1, "66", 715)
rec("POWER-ETHERNET-MIB", "pethMainPseOperStatus", 1, "2", PSE_ON)
rec("POWER-ETHERNET-MIB", "pethMainPseConsumptionPower", 1, "66", 44)  # sum of switch 1's consumption, watts
rec("POWER-ETHERNET-MIB", "pethMainPsePower", 2, "66", 715)
rec("POWER-ETHERNET-MIB", "pethMainPseOperStatus", 2, "2", PSE_ON)
rec("POWER-ETHERNET-MIB", "pethMainPseConsumptionPower", 2, "66", 22)  # sum of switch 2's consumption, watts

# ---------------------------------------------------------------------------
# CISCO-PORT-SECURITY-MIB: a couple of configured access ports
# ---------------------------------------------------------------------------

PORT_SECURITY = {
    1: (TRUE, 3, 1),  # Gi1/0/1: enabled, max 3, currently 1 learned
    9: (TRUE, 3, 1),  # Gi2/0/1: enabled, max 3, currently 1 learned
    2: (FALSE, 1, 0),  # Gi1/0/2: not enabled
    10: (FALSE, 1, 0),  # Gi2/0/2: not enabled
}
for if_index, (enabled, max_secure, current) in PORT_SECURITY.items():
    rec("CISCO-PORT-SECURITY-MIB", "cpsIfPortSecurityEnable", if_index, "2", enabled)
    rec("CISCO-PORT-SECURITY-MIB", "cpsIfMaxSecureMacAddr", if_index, "2", max_secure)
    rec("CISCO-PORT-SECURITY-MIB", "cpsIfCurrentSecureMacAddrCount", if_index, "2", current)

# ---------------------------------------------------------------------------
# CISCO-CDP-MIB and LLDP-MIB: neighbours on the two primary uplinks, plus
# one CDP-only neighbour
# ---------------------------------------------------------------------------
# CDP is indexed directly by ifIndex; LLDP's local port number equals the
# bridge port (dot1dBasePort), not ifIndex — two different join keys for
# what looks like the same "which local port" question.

NEIGHBOURS = {
    1: {  # switch 1, Te1/1/1 (ifIndex 17)
        "if_index": 17,
        "device_id": "core-sw1.example.invalid",
        "device_port": "TenGigabitEthernet1/1/3",
        "platform": "cisco WS-C9500-24Y4C",
        "ip": "10.0.0.1",
        "protocols": ("cdp", "lldp"),
    },
    2: {  # switch 2, Te2/1/1 (ifIndex 19)
        "if_index": 19,
        "device_id": "core-sw2.example.invalid",
        "device_port": "TenGigabitEthernet1/1/4",
        "platform": "cisco WS-C9500-24Y4C",
        "ip": "10.0.0.2",
        "protocols": ("cdp", "lldp"),
    },
    3: {  # switch 1, Te1/1/2 (ifIndex 18): an older aggregation switch
        # that never speaks LLDP, only CDP. Every other neighbour in this
        # fixture answers both protocols, which would let a script skip
        # CDP entirely and never notice; this one exercises the CDP-only
        # branch for real.
        "if_index": 18,
        "device_id": "legacy-agg1.example.invalid",
        "device_port": "FastEthernet0/1",
        "platform": "cisco WS-C2960X-24TS-L",
        "ip": "10.0.0.9",
        "protocols": ("cdp",),
    },
}

for member, neighbour in NEIGHBOURS.items():
    if_index = neighbour["if_index"]
    idx = f"{if_index}.1"
    # cdpCacheIfIndex and cdpCacheDeviceIndex are not-accessible (see
    # NOT_ACCESSIBLE): both arcs of idx above are the table's own index,
    # recoverable only by decoding the instance OID.
    ip_octets = "".join(f"{int(o):02x}" for o in neighbour["ip"].split("."))
    rec("CISCO-CDP-MIB", "cdpCacheAddress", idx, "4x", ip_octets)
    rec("CISCO-CDP-MIB", "cdpCacheDeviceId", idx, "4", neighbour["device_id"])
    rec("CISCO-CDP-MIB", "cdpCacheDevicePort", idx, "4", neighbour["device_port"])
    rec("CISCO-CDP-MIB", "cdpCachePlatform", idx, "4", neighbour["platform"])
    rec("CISCO-CDP-MIB", "cdpCacheCapabilities", idx, "4x", "00000028")  # switching + IGMP snooping

    if "lldp" not in neighbour["protocols"]:
        # A CDP-only neighbour (see NEIGHBOURS above): no lldpLocPortTable
        # or lldpRemTable rows for this local port at all, so a script
        # relying on LLDP alone finds nothing here and only the CDP walk
        # above recovers this neighbour.
        continue

    local_port_num = BRIDGE_PORT_OF_IFINDEX[if_index]  # == dot1dBasePort for this port
    local_name = IF_META[if_index][1]
    # lldpLocPortNum is not-accessible (see NOT_ACCESSIBLE): it is this
    # table's index, recoverable only by decoding the instance OID.
    rec("LLDP-MIB", "lldpLocPortId", local_port_num, "4", local_name)
    rec("LLDP-MIB", "lldpLocPortDesc", local_port_num, "4", IF_META[if_index][0])

    rem_idx = f"0.{local_port_num}.1"
    rec("LLDP-MIB", "lldpRemChassisId", rem_idx, "4x", mac_hex(f"aa:bb:cc:dd:00:0{member}"))
    rec("LLDP-MIB", "lldpRemPortId", rem_idx, "4", neighbour["device_port"])
    rec("LLDP-MIB", "lldpRemPortDesc", rem_idx, "4", neighbour["device_port"])
    rec("LLDP-MIB", "lldpRemSysName", rem_idx, "4", neighbour["device_id"])

# ---------------------------------------------------------------------------
# CISCO-CONFIG-MAN-MIB: config-changed / config-saved timestamps
# ---------------------------------------------------------------------------
# LastChanged > LastSaved on purpose: this stack has an unsaved change.

rec("CISCO-CONFIG-MAN-MIB", "ccmHistoryRunningLastChanged", 0, "67", 91234567)
rec("CISCO-CONFIG-MAN-MIB", "ccmHistoryRunningLastSaved", 0, "67", 45678901)
rec("CISCO-CONFIG-MAN-MIB", "ccmHistoryStartupLastChanged", 0, "67", 12345678)

# ---------------------------------------------------------------------------
# CISCO-PROCESS-MIB and CISCO-ENHANCED-MEMPOOL-MIB
# ---------------------------------------------------------------------------

CPU_READINGS = {1: (12, 10, 9), 2: (8, 7, 6)}  # cpmCPUTotalIndex -> (5s, 1m, 5m)
for cpu_index, (five_sec, one_min, five_min) in CPU_READINGS.items():
    rec("CISCO-PROCESS-MIB", "cpmCPUTotal5secRev", cpu_index, "66", five_sec)
    rec("CISCO-PROCESS-MIB", "cpmCPUTotal1minRev", cpu_index, "66", one_min)
    rec("CISCO-PROCESS-MIB", "cpmCPUTotal5minRev", cpu_index, "66", five_min)

MEMORY_POOL_INDEX = 1  # "Processor" pool
MEMORY_READINGS = {
    chassis1.index: (612_345_678, 387_654_322, 190_000_000),
    chassis2.index: (598_112_233, 401_887_767, 205_500_000),
}
for entity_index, (used, free, largest_free) in MEMORY_READINGS.items():
    idx = f"{entity_index}.{MEMORY_POOL_INDEX}"
    rec("CISCO-ENHANCED-MEMPOOL-MIB", "cempMemPoolUsed", idx, "66", used)
    rec("CISCO-ENHANCED-MEMPOOL-MIB", "cempMemPoolFree", idx, "66", free)
    rec("CISCO-ENHANCED-MEMPOOL-MIB", "cempMemPoolLargestFree", idx, "66", largest_free)

# ---------------------------------------------------------------------------
# Referential integrity (decision 46): the citation checker and cite()
# guarantee every OID this file emits is attributable to
# reference/oids.csv, which says nothing about whether the relationships
# between the values it emits actually hold. Eight later slices join on
# exactly those relationships, so a dangling reference must abort the
# build rather than produce a file. This runs after every table above has
# been built and before anything is written to disk.
# ---------------------------------------------------------------------------


def assert_referential_integrity() -> None:
    entity_by_index = {entity.index: entity for entity in entities}

    # Containment: exactly one root, every parent resolves, no cycle.
    roots = [entity for entity in entities if entity.contained_in == 0]
    if len(roots) != 1:
        raise SystemExit(
            "referential integrity: expected exactly one containment "
            f"root (entPhysicalContainedIn == 0), found {len(roots)}: "
            f"{[entity.index for entity in roots]}"
        )
    for entity in entities:
        if entity.contained_in == 0:
            continue
        if entity.contained_in not in entity_by_index:
            raise SystemExit(
                f"referential integrity: entPhysicalIndex {entity.index} "
                f"({entity.name}) is contained in {entity.contained_in}, "
                "which does not exist"
            )
    for entity in entities:
        visited = {entity.index}
        current = entity
        while current.contained_in != 0:
            current = entity_by_index[current.contained_in]
            if current.index in visited:
                raise SystemExit(
                    "referential integrity: containment cycle reaching "
                    f"entPhysicalIndex {entity.index} ({entity.name})"
                )
            visited.add(current.index)

    # Every ifIndex referenced outside IF_META resolves to a real interface.
    def require_if_index(if_index: int, where: str) -> None:
        if if_index not in IF_META:
            raise SystemExit(
                f"referential integrity: {where} references ifIndex "
                f"{if_index}, which does not exist"
            )

    # Every entPhysicalIndex referenced outside entities[] exists.
    def require_entity_index(entity_index: int, where: str) -> None:
        if entity_index not in entity_by_index:
            raise SystemExit(
                f"referential integrity: {where} references "
                f"entPhysicalIndex {entity_index}, which does not exist"
            )

    for if_index, entity_index in PORT_ENTITY_INDEX.items():
        require_if_index(if_index, "PORT_ENTITY_INDEX")
        require_entity_index(entity_index, "PORT_ENTITY_INDEX")

    for host_if_index in TRANSCEIVER_HOST_IF_INDEX.values():
        require_if_index(host_if_index, "TRANSCEIVER_HOST_IF_INDEX")

    for neighbour in NEIGHBOURS.values():
        require_if_index(neighbour["if_index"], "NEIGHBOURS")

    for group, profile, poe_ifindex in (
        (1, POE_PROFILE_SW1, POE_IFINDEX_SW1),
        (2, POE_PROFILE_SW2, POE_IFINDEX_SW2),
    ):
        for port in profile:
            if_index = poe_ifindex[port]
            require_if_index(if_index, f"POE_PROFILE_SW{group}")
            require_entity_index(
                PORT_ENTITY_INDEX[if_index], f"POE_PROFILE_SW{group}"
            )

    for if_index in BRIDGE_PORT_IF_INDEXES:
        require_if_index(if_index, "BRIDGE_PORT_IF_INDEXES")

    for entity_index in MEMORY_READINGS:
        require_entity_index(entity_index, "MEMORY_READINGS")


assert_referential_integrity()

# ---------------------------------------------------------------------------
# Write, sorted in component-wise numeric OID order
# ---------------------------------------------------------------------------


def oid_sort_key(entry: tuple[str, str, str]) -> tuple[int, ...]:
    return tuple(int(part) for part in entry[0].split("."))


records.sort(key=oid_sort_key)

OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
with OUTPUT_PATH.open("w", encoding="ascii", newline="\n") as fh:
    # snmpsim reads .snmprec as iso-8859-1 bytes; ASCII-only output means
    # there is no encoding to get wrong between here and the responder.
    for oid_str, tag, value in records:
        fh.write(f"{oid_str}|{tag}|{value}\n")

print(f"wrote {len(records)} records to {OUTPUT_PATH.relative_to(REPO_ROOT)}")
