#!/usr/bin/env python3
"""Port audit: one row per switchport, against a Catalyst 9300.

    port-audit.py [--backend subprocess|pysnmp] CREDENTIALS_FILE AGENT

``CREDENTIALS_FILE`` is the shared ``KEY=VALUE`` format
``lib/snmpaudit/credentials.py`` reads (see ``lib/snmp_credentials.example``);
``AGENT`` is ``host:port``, for example ``127.0.0.1:11161`` for the offline
lab. Prints a tab-separated table to stdout, one header row and one row per
switchport (every interface whose ``ifType`` is ``ethernetCsmacd`` or
``ieee8023adLag``; an SVI such as ``Vlan1`` is not a switchport and is left
out). MIB-support probe results go to stderr, not stdout, so stdout stays a
clean table a reader can pipe into anything.

Columns, in order: ``ifIndex ifName ifAlias adminStatus operStatus
speedMbps duplex vlanRole vlanId neighbor neighborPort neighborSource
poeStatus poeDrawMw macCount inErrors outErrors``. A field with no value is
a single ``-``, never blank, so a reader (or a script) can always tell "no
data" from "an empty string was the data." ``neighborSource`` is ``lldp``
or ``cdp``: LLDP is preferred when both answer for a port, since it is the
vendor-neutral standard, but naming which one actually answered is what
keeps the two distinguishable instead of one silently masking the other.

``scripts/port-audit.sh`` is the same audit in bash; the two are proved to
produce byte-identical output against the lab in
``tests/test_port_audit.sh``, and ``docs/10-port-audit.md`` explains the
design in prose. See that document for why this file resolves three index
mappings explicitly and separately rather than assuming any of them equals
ifIndex, and for decision 47 on the four objects it must never fetch as a
column because their own MIBs declare them not-accessible.
"""

from __future__ import annotations

import argparse
import csv
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from _arg_check import check_arg_order

from lib.snmpaudit.backends import WalkError
from lib.snmpaudit.credentials import CredentialsError, load_credentials

# ---------------------------------------------------------------------------
# Every numeric OID below is a row in reference/oids.csv; this file
# introduces none of its own (the citation checker enforces that against
# this file too). Named as MODULE.object for the probe/error messages.
# ---------------------------------------------------------------------------

IF_TYPE = "1.3.6.1.2.1.2.2.1.3"
IF_ADMIN_STATUS = "1.3.6.1.2.1.2.2.1.7"
IF_OPER_STATUS = "1.3.6.1.2.1.2.2.1.8"
IF_IN_ERRORS = "1.3.6.1.2.1.2.2.1.14"
IF_OUT_ERRORS = "1.3.6.1.2.1.2.2.1.20"
IF_NAME = "1.3.6.1.2.1.31.1.1.1.1"
IF_HIGH_SPEED = "1.3.6.1.2.1.31.1.1.1.15"
IF_ALIAS = "1.3.6.1.2.1.31.1.1.1.18"

DOT3_STATS_DUPLEX_STATUS = "1.3.6.1.2.1.10.7.2.1.19"  # EtherLike-MIB

DOT1D_BASE_PORT_IF_INDEX = "1.3.6.1.2.1.17.1.4.1.2"  # BRIDGE-MIB
DOT1D_TP_FDB_PORT = "1.3.6.1.2.1.17.4.3.1.2"  # BRIDGE-MIB

DOT1Q_VLAN_STATIC_NAME = "1.3.6.1.2.1.17.7.1.4.3.1.1"  # Q-BRIDGE-MIB, probed only

VM_VLAN = "1.3.6.1.4.1.9.9.68.1.2.2.1.2"  # CISCO-VLAN-MEMBERSHIP-MIB
VLAN_TRUNK_PORT_NATIVE_VLAN = "1.3.6.1.4.1.9.9.46.1.6.1.1.5"  # CISCO-VTP-MIB
VLAN_TRUNK_PORT_DYNAMIC_STATUS = "1.3.6.1.4.1.9.9.46.1.6.1.1.14"  # CISCO-VTP-MIB

CDP_CACHE_DEVICE_ID = "1.3.6.1.4.1.9.9.23.1.2.1.1.6"  # CISCO-CDP-MIB
CDP_CACHE_DEVICE_PORT = "1.3.6.1.4.1.9.9.23.1.2.1.1.7"  # CISCO-CDP-MIB

LLDP_LOC_PORT_DESC = "1.0.8802.1.1.2.1.3.7.1.4"  # LLDP-MIB, probed only (see probe_table below)
LLDP_REM_PORT_ID = "1.0.8802.1.1.2.1.4.1.1.7"  # LLDP-MIB
LLDP_REM_SYS_NAME = "1.0.8802.1.1.2.1.4.1.1.9"  # LLDP-MIB

PETH_MAIN_PSE_OPER_STATUS = "1.3.6.1.2.1.105.1.3.1.1.3"  # POWER-ETHERNET-MIB, probed only
PETH_PSE_PORT_DETECTION_STATUS = "1.3.6.1.2.1.105.1.1.1.6"  # POWER-ETHERNET-MIB
CPE_EXT_PSE_PORT_PWR_CONSUMPTION = "1.3.6.1.4.1.9.9.402.1.2.1.9"  # CISCO-POWER-ETHERNET-EXT-MIB
CPE_EXT_PSE_PORT_ENT_PHY_INDEX = "1.3.6.1.4.1.9.9.402.1.2.1.11"  # CISCO-POWER-ETHERNET-EXT-MIB

ENT_ALIAS_MAPPING_IDENTIFIER = "1.3.6.1.2.1.47.1.3.2.1.2"  # ENTITY-MIB

# ifType (IANAifType-MIB, via IF-MIB::ifType) values a switchport can hold.
IF_TYPE_ETHERNET_CSMACD = "6"
IF_TYPE_IEEE8023AD_LAG = "161"
SWITCHPORT_IF_TYPES = frozenset({IF_TYPE_ETHERNET_CSMACD, IF_TYPE_IEEE8023AD_LAG})

ABSENT = "-"

COLUMNS = (
    "ifIndex", "ifName", "ifAlias", "adminStatus", "operStatus",
    "speedMbps", "duplex", "vlanRole", "vlanId", "neighbor", "neighborPort",
    "neighborSource", "poeStatus", "poeDrawMw", "macCount", "inErrors", "outErrors",
)


def _make_backend(name: str, host: str, port: int, credentials):
    if name == "subprocess":
        from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend

        return SubprocessBackend(host, port, credentials)
    if name == "pysnmp":
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        return PysnmpBackend(host, port, credentials)
    raise ValueError(f"unknown backend {name!r}: choose 'subprocess' or 'pysnmp'")


def _parse_agent(agent: str) -> tuple[str, int]:
    host, _, port = agent.rpartition(":")
    if not host or not port.isdigit():
        raise ValueError(f"AGENT must be host:port, got {agent!r}")
    return host, int(port)


def _suffix(oid: str, base: str) -> str:
    """The instance suffix of ``oid`` under ``base``: everything after
    ``base.``. Callers already know ``oid`` is a descendant of ``base``
    because it came from walking it.
    """
    return oid[len(base) + 1:]


def _instance_parts(oid: str, base: str) -> list[str]:
    return _suffix(oid, base).split(".")


def load_enum_labels(module: str, object_name: str) -> dict[str, str]:
    """Read the label for each integer value ``object_name`` (in
    ``module``) can hold, straight from ``reference/enums.csv`` rather than
    a copy of it embedded in this script, so the two never drift apart.
    """
    labels: dict[str, str] = {}
    path = REPO_ROOT / "reference" / "enums.csv"
    with path.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            if row["mib_module"] == module and row["object_name"] == object_name:
                labels[row["value"]] = row["label"]
    return labels


class MibProbeResult:
    SUPPORTED = "supported"
    UNSUPPORTED = "unsupported"
    UNREACHABLE = "unreachable"
    # A walk of a *neighbour-cache* table (CISCO-CDP-MIB's cdpCacheTable is
    # the one case here with no always-populated alternative cited) coming
    # back empty never distinguishes "not implemented" from "implemented,
    # nothing discovered yet" (decision 72). INDETERMINATE names that third
    # outcome honestly instead of collapsing it into UNSUPPORTED, which
    # would tell an operator CDP is off on a switch where it's merely quiet.
    INDETERMINATE = "indeterminate"


def probe_table(backend, base_oid: str) -> str:
    """Whether the agent implements anything under ``base_oid``, walking a
    table whose population does not depend on anything outside the agent
    itself (a local port table, a per-PSE status, ...), so an empty result
    means "not implemented" and nothing else. The walk-based counterpart to
    ``lib/snmpaudit/mib_support.probe`` (a targeted ``GET`` needing one
    known instance) for a table where no single instance is known ahead of
    time. Mirrors ``lib/snmp_common.sh``'s ``snmp_probe_mib`` (decision
    16): never conflate "the agent answered but has nothing here" with
    "the agent didn't answer at all." Do not point this at a table whose
    rows depend on external discovery (a neighbour cache): use
    ``probe_cache_table`` for that (decision 72).
    """
    try:
        rows = backend.walk(base_oid)
    except WalkError:
        return MibProbeResult.UNREACHABLE
    return MibProbeResult.SUPPORTED if rows else MibProbeResult.UNSUPPORTED


def probe_cache_table(backend, base_oid: str) -> str:
    """The same probe as ``probe_table``, for the one shape it must not be
    used on: a neighbour-cache table (CISCO-CDP-MIB's ``cdpCacheTable``),
    empty on a switch with nothing plugged into it yet regardless of
    whether CDP is even enabled. No always-populated object is cited for
    CISCO-CDP-MIB (unlike LLDP-MIB, which has ``lldpLocPortTable``, or
    POWER-ETHERNET-MIB, which has ``pethMainPseOperStatus``), so an empty
    result here reports MibProbeResult.INDETERMINATE rather than
    UNSUPPORTED (decision 72): honest about what a zero-row walk can and
    cannot prove, instead of a confident wrong answer.
    """
    try:
        rows = backend.walk(base_oid)
    except WalkError:
        return MibProbeResult.UNREACHABLE
    return MibProbeResult.SUPPORTED if rows else MibProbeResult.INDETERMINATE


def report_mib_support(backend, out) -> dict[str, str]:
    """Probe every optional MIB this audit depends on, print the outcome
    to ``out`` (stderr in ``main``), and return the results so callers can
    skip a table gracefully rather than walking one the probe already
    said is empty. Q-BRIDGE-MIB is probed too even though this audit does
    not read it: this lab's fixture deliberately omits it (decision 16),
    and reporting it unsupported here is the honest alternative to a
    script that silently assumed a MIB was present because a published
    support list said so.

    LLDP-MIB and POWER-ETHERNET-MIB are each probed through an
    always-populated object from their *local* side (``lldpLocPortDesc``,
    ``pethMainPseOperStatus``) rather than the neighbour-dependent or
    per-port objects this audit actually reads: a switch with LLDP running
    and no neighbour yet, or PoE hardware with nothing drawing power, must
    still report supported, not unsupported (decision 72). CISCO-CDP-MIB
    has no such object cited, so it goes through ``probe_cache_table``
    instead and can report ``indeterminate``.
    """
    checks = (
        (probe_table, "BRIDGE-MIB", DOT1D_BASE_PORT_IF_INDEX),
        (probe_table, "EtherLike-MIB", DOT3_STATS_DUPLEX_STATUS),
        (probe_table, "Q-BRIDGE-MIB", DOT1Q_VLAN_STATIC_NAME),
        (probe_table, "CISCO-VLAN-MEMBERSHIP-MIB", VM_VLAN),
        (probe_table, "CISCO-VTP-MIB", VLAN_TRUNK_PORT_NATIVE_VLAN),
        (probe_cache_table, "CISCO-CDP-MIB", CDP_CACHE_DEVICE_ID),
        (probe_table, "LLDP-MIB", LLDP_LOC_PORT_DESC),
        (probe_table, "POWER-ETHERNET-MIB", PETH_MAIN_PSE_OPER_STATUS),
        (probe_table, "CISCO-POWER-ETHERNET-EXT-MIB", CPE_EXT_PSE_PORT_ENT_PHY_INDEX),
        (probe_table, "ENTITY-MIB", ENT_ALIAS_MAPPING_IDENTIFIER),
    )
    results: dict[str, str] = {}
    for probe_fn, name, base_oid in checks:
        outcome = probe_fn(backend, base_oid)
        results[name] = outcome
        print(f"{name}: {outcome}", file=out)
    return results


# ---------------------------------------------------------------------------
# Mapping 1: bridge port -> ifIndex (BRIDGE-MIB), and its use translating
# the learned-MAC-address count per port.
# ---------------------------------------------------------------------------


def bridge_port_to_ifindex_map(backend) -> dict[str, str]:
    """dot1dBasePortIfIndex, keyed by the bridge port number
    (dot1dBasePort) that forms its instance suffix. This is the one
    translation both the FDB step below and the LLDP step need: a bridge
    port number is not an ifIndex (docs/10, decision 47's cousin problem
    for LLDP), and this fixture deliberately offsets the two so a script
    that assumes they're equal fails here instead of coincidentally
    working.
    """
    mapping: dict[str, str] = {}
    for row in backend.walk(DOT1D_BASE_PORT_IF_INDEX):
        bridge_port = _suffix(row.oid, DOT1D_BASE_PORT_IF_INDEX)
        mapping[bridge_port] = row.value
    return mapping


def mac_counts_by_ifindex(backend, bridge_port_to_ifindex: dict[str, str]) -> dict[str, int]:
    """How many learned MAC addresses (BRIDGE-MIB's dot1dTpFdbPort) sit on
    each ifIndex, having translated every bridge port number through
    ``bridge_port_to_ifindex`` first. A dot1dTpFdbPort value of ``0``
    means the address is not currently assigned to any port (RFC 4188)
    and is not counted. A bridge port this fixture's own
    dot1dBasePortIfIndex table doesn't know about is skipped rather than
    guessed at.
    """
    counts: dict[str, int] = {}
    for row in backend.walk(DOT1D_TP_FDB_PORT):
        bridge_port = row.value
        if bridge_port == "0":
            continue
        ifindex = bridge_port_to_ifindex.get(bridge_port)
        if ifindex is None:
            continue
        counts[ifindex] = counts.get(ifindex, 0) + 1
    return counts


# ---------------------------------------------------------------------------
# Mapping 2: LLDP local port number -> ifIndex, via the same bridge-port
# translation, decoded from the instance OID because lldpLocPortNum is
# not-accessible (decision 47).
# ---------------------------------------------------------------------------


def lldp_neighbors_by_ifindex(
    backend, bridge_port_to_ifindex: dict[str, str]
) -> dict[str, tuple[str, str]]:
    """ifIndex -> (neighbour system name, neighbour port id), from
    lldpRemTable. ``lldpRemLocalPortNum`` is not-accessible on this agent;
    its value is the middle component of the row's own instance OID
    (``lldpRemTimeMark.lldpRemLocalPortNum.lldpRemIndex``), never a column
    this function fetches. On an 802.1Q bridge that local port number
    equals dot1dBasePort, per LLDP-MIB's own ``LldpPortNumber`` textual
    convention, not ifIndex, so it goes through the same
    ``bridge_port_to_ifindex`` translation table 1 built.

    The multi-neighbour rule: a local port can have more than one
    ``lldpRemIndex`` (a hub between the switch and several LLDP speakers,
    for instance), and this dict has room for exactly one neighbour per
    ifIndex. The last row the walk visits for a given local port number
    wins, which for this table means the highest ``lldpRemIndex``, because
    dict assignment inside the loop below overwrites rather than merges.
    ``scripts/port-audit.sh``'s ``_pa_lookup`` keeps the same rule
    deliberately, for the same reason it needs one here: two scripts
    silently picking different neighbours for the same over-subscribed
    port would be exactly the kind of disagreement this slice's own
    cross-language check exists to catch.
    """
    sys_names: dict[str, str] = {}
    for row in backend.walk(LLDP_REM_SYS_NAME):
        _time_mark, local_port_num, _rem_index = _instance_parts(row.oid, LLDP_REM_SYS_NAME)
        ifindex = bridge_port_to_ifindex.get(local_port_num)
        if ifindex is not None:
            sys_names[ifindex] = row.value

    port_ids: dict[str, str] = {}
    for row in backend.walk(LLDP_REM_PORT_ID):
        _time_mark, local_port_num, _rem_index = _instance_parts(row.oid, LLDP_REM_PORT_ID)
        ifindex = bridge_port_to_ifindex.get(local_port_num)
        if ifindex is not None:
            port_ids[ifindex] = row.value

    return {
        ifindex: (sys_names[ifindex], port_ids.get(ifindex, ABSENT))
        for ifindex in sys_names
    }


def cdp_neighbors_by_ifindex(backend) -> dict[str, tuple[str, str]]:
    """ifIndex -> (neighbour device id, neighbour port). cdpCacheIfIndex
    is not-accessible on this agent (decision 47); it is also, unlike the
    bridge/LLDP port tables, defined as equal to ifIndex directly
    (CISCO-CDP-MIB), so the first component of cdpCacheTable's own
    instance OID (``cdpCacheIfIndex.cdpCacheDeviceIndex``) is read as
    ifIndex with no further translation, decoded rather than fetched.

    Same multi-neighbour rule as ``lldp_neighbors_by_ifindex`` above: the
    highest ``cdpCacheDeviceIndex`` on a port wins, because dict
    assignment overwrites during the walk.
    """
    device_ids: dict[str, str] = {}
    for row in backend.walk(CDP_CACHE_DEVICE_ID):
        ifindex, _device_index = _instance_parts(row.oid, CDP_CACHE_DEVICE_ID)
        device_ids[ifindex] = row.value

    device_ports: dict[str, str] = {}
    for row in backend.walk(CDP_CACHE_DEVICE_PORT):
        ifindex, _device_index = _instance_parts(row.oid, CDP_CACHE_DEVICE_PORT)
        device_ports[ifindex] = row.value

    return {
        ifindex: (device_ids[ifindex], device_ports.get(ifindex, ABSENT))
        for ifindex in device_ids
    }


# ---------------------------------------------------------------------------
# Mapping 3: PoE (pethPsePortGroupIndex, pethPsePortIndex) -> ifIndex,
# closed through ENTITY-MIB rather than assumed from the group/port
# numbers.
# ---------------------------------------------------------------------------


def poe_ifindex_map(backend) -> dict[str, str]:
    """(group.port) -> ifIndex, closing the loop
    CISCO-POWER-ETHERNET-EXT-MIB itself leaves open: walk
    cpeExtPsePortEntPhyIndex to get each PoE port's entPhysicalIndex, then
    entAliasMappingIdentifier to get that entity's ifIndex.
    entAliasMappingIdentifier's value is a full RowPointer OID
    (``ifIndex.<N>``, i.e. the ifIndex column of ifTable at instance N);
    its own trailing arc is read as the ifIndex, per
    reference/oids.csv's own note on this object, not composed from the
    PoE group/port numbers, which is documented as merely conventional
    and unspecified (decision 12).
    """
    ent_phys_index_by_group_port: dict[str, str] = {}
    for row in backend.walk(CPE_EXT_PSE_PORT_ENT_PHY_INDEX):
        group_port = _suffix(row.oid, CPE_EXT_PSE_PORT_ENT_PHY_INDEX)
        ent_phys_index_by_group_port[group_port] = row.value

    ifindex_by_ent_phys_index: dict[str, str] = {}
    for row in backend.walk(ENT_ALIAS_MAPPING_IDENTIFIER):
        ent_phys_index, _logical_index = _instance_parts(row.oid, ENT_ALIAS_MAPPING_IDENTIFIER)
        ifindex_by_ent_phys_index[ent_phys_index] = row.value.rsplit(".", 1)[-1]

    mapping: dict[str, str] = {}
    for group_port, ent_phys_index in ent_phys_index_by_group_port.items():
        ifindex = ifindex_by_ent_phys_index.get(ent_phys_index)
        if ifindex is not None:
            mapping[group_port] = ifindex
    return mapping


def poe_by_ifindex(
    backend, poe_status_labels: dict[str, str]
) -> dict[str, tuple[str, str]]:
    """ifIndex -> (PoE detection status label, power draw in mW), via
    ``poe_ifindex_map`` above; a port with no PoE (an uplink, the
    port-channel) simply has no entry.
    """
    group_port_to_ifindex = poe_ifindex_map(backend)

    status_by_group_port: dict[str, str] = {}
    for row in backend.walk(PETH_PSE_PORT_DETECTION_STATUS):
        group_port = _suffix(row.oid, PETH_PSE_PORT_DETECTION_STATUS)
        status_by_group_port[group_port] = poe_status_labels.get(row.value, row.value)

    draw_by_group_port: dict[str, str] = {}
    for row in backend.walk(CPE_EXT_PSE_PORT_PWR_CONSUMPTION):
        group_port = _suffix(row.oid, CPE_EXT_PSE_PORT_PWR_CONSUMPTION)
        draw_by_group_port[group_port] = row.value

    result: dict[str, tuple[str, str]] = {}
    for group_port, ifindex in group_port_to_ifindex.items():
        status = status_by_group_port.get(group_port, ABSENT)
        draw = draw_by_group_port.get(group_port, ABSENT)
        result[ifindex] = (status, draw)
    return result


# ---------------------------------------------------------------------------
# VLAN role: access (CISCO-VLAN-MEMBERSHIP-MIB, indexed directly by
# ifIndex) or trunk (CISCO-VTP-MIB's vlanTrunkPortTable, also indexed
# directly by ifIndex, unlike the bridge/LLDP tables above). No
# translation is needed here, only decoding the not-accessible
# vlanTrunkPortIfIndex from the instance OID instead of fetching it
# (decision 47).
# ---------------------------------------------------------------------------


def vlan_roles_by_ifindex(backend, trunk_status_labels: dict[str, str]) -> dict[str, tuple[str, str]]:
    roles: dict[str, tuple[str, str]] = {}

    for row in backend.walk(VM_VLAN):
        ifindex = _suffix(row.oid, VM_VLAN)
        roles[ifindex] = ("access", row.value)

    native_vlan_by_ifindex: dict[str, str] = {}
    for row in backend.walk(VLAN_TRUNK_PORT_NATIVE_VLAN):
        ifindex = _suffix(row.oid, VLAN_TRUNK_PORT_NATIVE_VLAN)
        native_vlan_by_ifindex[ifindex] = row.value

    for row in backend.walk(VLAN_TRUNK_PORT_DYNAMIC_STATUS):
        ifindex = _suffix(row.oid, VLAN_TRUNK_PORT_DYNAMIC_STATUS)
        if trunk_status_labels.get(row.value) == "trunking":
            roles[ifindex] = ("trunk", native_vlan_by_ifindex.get(ifindex, ABSENT))

    return roles


# ---------------------------------------------------------------------------
# ifTable / ifXTable / EtherLike-MIB: the columns that need no index
# translation at all.
# ---------------------------------------------------------------------------


def build_ports(backend) -> dict[str, dict[str, str]]:
    ports: dict[str, dict[str, str]] = {}

    for row in backend.walk(IF_TYPE):
        ifindex = _suffix(row.oid, IF_TYPE)
        if row.value in SWITCHPORT_IF_TYPES:
            ports[ifindex] = {}

    def fill(base_oid: str, key: str) -> None:
        for row in backend.walk(base_oid):
            ifindex = _suffix(row.oid, base_oid)
            if ifindex in ports:
                ports[ifindex][key] = row.value

    fill(IF_NAME, "ifName")
    fill(IF_ALIAS, "ifAlias")
    fill(IF_ADMIN_STATUS, "adminStatus")
    fill(IF_OPER_STATUS, "operStatus")
    fill(IF_HIGH_SPEED, "speedMbps")
    fill(DOT3_STATS_DUPLEX_STATUS, "duplex")
    fill(IF_IN_ERRORS, "inErrors")
    fill(IF_OUT_ERRORS, "outErrors")

    return ports


def render_row(fields: dict[str, str]) -> str:
    return "\t".join(fields.get(column, ABSENT) for column in COLUMNS)


def audit(backend, out=sys.stdout, err=sys.stderr) -> None:
    mib_support = report_mib_support(backend, err)

    admin_labels = load_enum_labels("IF-MIB", "ifAdminStatus")
    oper_labels = load_enum_labels("IF-MIB", "ifOperStatus")
    duplex_labels = load_enum_labels("EtherLike-MIB", "dot3StatsDuplexStatus")
    poe_status_labels = load_enum_labels("POWER-ETHERNET-MIB", "pethPsePortDetectionStatus")
    trunk_status_labels = load_enum_labels("CISCO-VTP-MIB", "vlanTrunkPortDynamicStatus")

    ports = build_ports(backend)

    bridge_port_to_ifindex = (
        bridge_port_to_ifindex_map(backend)
        if mib_support["BRIDGE-MIB"] == MibProbeResult.SUPPORTED
        else {}
    )
    mac_counts = (
        mac_counts_by_ifindex(backend, bridge_port_to_ifindex) if bridge_port_to_ifindex else {}
    )

    lldp_neighbors = (
        lldp_neighbors_by_ifindex(backend, bridge_port_to_ifindex)
        if mib_support["LLDP-MIB"] == MibProbeResult.SUPPORTED and bridge_port_to_ifindex
        else {}
    )
    cdp_neighbors = (
        cdp_neighbors_by_ifindex(backend)
        # SUPPORTED and INDETERMINATE both attempt the walk (decision 72):
        # an INDETERMINATE probe means "cannot tell disabled from quiet,"
        # not "definitely nothing there," and the walk itself is what
        # actually finds out. A genuinely unsupported table just walks
        # empty either way, so trying costs nothing.
        if mib_support["CISCO-CDP-MIB"] in (MibProbeResult.SUPPORTED, MibProbeResult.INDETERMINATE)
        else {}
    )

    vlan_roles = {}
    if (
        mib_support["CISCO-VLAN-MEMBERSHIP-MIB"] == MibProbeResult.SUPPORTED
        or mib_support["CISCO-VTP-MIB"] == MibProbeResult.SUPPORTED
    ):
        vlan_roles = vlan_roles_by_ifindex(backend, trunk_status_labels)

    poe = (
        poe_by_ifindex(backend, poe_status_labels)
        if mib_support["POWER-ETHERNET-MIB"] == MibProbeResult.SUPPORTED
        and mib_support["CISCO-POWER-ETHERNET-EXT-MIB"] == MibProbeResult.SUPPORTED
        # ENTITY-MIB closes mapping 3's last join (entAliasMappingIdentifier
        # -> ifIndex); without it poe_ifindex_map can't place a single
        # reading, so a broken chain here must show as -, not as PoE data
        # silently going missing.
        and mib_support["ENTITY-MIB"] == MibProbeResult.SUPPORTED
        else {}
    )

    print("\t".join(COLUMNS), file=out)
    for ifindex in sorted(ports, key=int):
        fields = dict(ports[ifindex])
        fields["ifIndex"] = ifindex
        fields.setdefault("ifName", ABSENT)
        fields["ifAlias"] = fields.get("ifAlias") or ABSENT
        fields["adminStatus"] = admin_labels.get(fields.get("adminStatus", ""), ABSENT)
        fields["operStatus"] = oper_labels.get(fields.get("operStatus", ""), ABSENT)
        fields.setdefault("speedMbps", ABSENT)
        fields["duplex"] = duplex_labels.get(fields.get("duplex", ""), ABSENT)
        fields.setdefault("inErrors", ABSENT)
        fields.setdefault("outErrors", ABSENT)

        role, vlan_id = vlan_roles.get(ifindex, (ABSENT, ABSENT))
        fields["vlanRole"] = role
        fields["vlanId"] = vlan_id

        if ifindex in lldp_neighbors:
            name, port = lldp_neighbors[ifindex]
            source = "lldp"
        elif ifindex in cdp_neighbors:
            name, port = cdp_neighbors[ifindex]
            source = "cdp"
        else:
            name, port, source = ABSENT, ABSENT, ABSENT
        fields["neighbor"] = name
        fields["neighborPort"] = port
        # Why this column exists: docs/10-port-audit.md, "Why
        # neighborSource exists".
        fields["neighborSource"] = source

        poe_status, poe_draw = poe.get(ifindex, (ABSENT, ABSENT))
        fields["poeStatus"] = poe_status
        fields["poeDrawMw"] = poe_draw

        # 0 and "-" mean different things (docstring above, "A field with
        # no value"): 0 is a port BRIDGE-MIB confirmed learned nothing,
        # "-" is a port this run never got to ask, because BRIDGE-MIB
        # itself came back unsupported. Collapsing the two would make an
        # unsupported MIB indistinguishable from a genuinely idle port.
        if mib_support["BRIDGE-MIB"] == MibProbeResult.SUPPORTED:
            fields["macCount"] = str(mac_counts.get(ifindex, 0))
        else:
            fields["macCount"] = ABSENT

        print(render_row(fields), file=out)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--backend", choices=("subprocess", "pysnmp"), default="subprocess",
        help="which SNMP backend to walk with (default: subprocess, needs only "
        "net-snmp's command-line tools; pysnmp needs the packages in requirements.txt)",
    )
    parser.add_argument("credentials_file", help="path to a KEY=VALUE credentials file")
    parser.add_argument("agent", help="host:port of the agent, e.g. 127.0.0.1:11161")
    args = parser.parse_args(argv)

    check_arg_order(args.credentials_file, args.agent, "port-audit.py")

    try:
        credentials = load_credentials(args.credentials_file)
    except CredentialsError as exc:
        print(f"port-audit.py: {exc}", file=sys.stderr)
        return 1

    try:
        host, port = _parse_agent(args.agent)
    except ValueError as exc:
        print(f"port-audit.py: {exc}", file=sys.stderr)
        return 1

    backend = _make_backend(args.backend, host, port, credentials)

    try:
        audit(backend)
    except WalkError as exc:
        print(f"port-audit.py: {exc}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
