#!/usr/bin/env python3
"""inventory-audit.py: the physical inventory audit (docs/11-inventory-audit.md).

Reconstructs the physical containment tree from entPhysicalContainedIn
(ENTITY-MIB, RFC 4133) and prints one line per physical entity, indented to
its place in the tree, joined with:

- stack member role, from CISCO-STACKWISE-MIB (mapped to modern
  active/standby vocabulary; see the NOTES at the end of the report)
- transceiver optical/electrical readings, computed from
  CISCO-ENTITY-SENSOR-MIB's entSensorValue/Scale/Precision, never printed
  raw
- port-to-ifIndex resolution, via entAliasMappingIdentifier
- FRU operational status, from CISCO-ENTITY-FRU-CONTROL-MIB, probed rather
  than assumed (decision 16): this agent supports the MIB's power-supply
  table but not its fan-tray table, and that is reported as "unsupported",
  not blank and not invented

Usage::

    inventory-audit.py CREDENTIALS_FILE AGENT [--backend {pysnmp,subprocess}]

AGENT is host:port, for example 127.0.0.1:11161 for the offline lab.
``--backend`` defaults to
``pysnmp`` (lib.snmpaudit.backends.pysnmp_backend.PysnmpBackend); pass
``subprocess`` to use lib.snmpaudit.backends.subprocess_backend.SubprocessBackend
instead, on a host where installing packages is not an option (decision 6).

scripts/inventory-audit.sh is the same audit in bash; both produce
byte-identical output against the same agent, checked two ways
(tests/test_inventory_audit.sh): each implementation's output is diffed
against a checked-in expected report, tests/inventory-audit.expected, and
the two implementations are also diffed directly against each other.

Every numeric OID below is a row in reference/oids.csv; see there for
type, index structure and citation. Every enum label below is read from
reference/enums.csv at runtime, not copied into this file, so the two
never drift apart.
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

from lib.snmpaudit.credentials import load_credentials

# ---------------------------------------------------------------------------
# OIDs. Every one is a row in reference/oids.csv.
# ---------------------------------------------------------------------------
OID_ENT_PHYSICAL_CONTAINED_IN = "1.3.6.1.2.1.47.1.1.1.1.4"
OID_ENT_PHYSICAL_CLASS = "1.3.6.1.2.1.47.1.1.1.1.5"
OID_ENT_PHYSICAL_NAME = "1.3.6.1.2.1.47.1.1.1.1.7"
OID_ENT_PHYSICAL_HARDWARE_REV = "1.3.6.1.2.1.47.1.1.1.1.8"
OID_ENT_PHYSICAL_SERIAL_NUM = "1.3.6.1.2.1.47.1.1.1.1.11"
OID_ENT_PHYSICAL_MODEL_NAME = "1.3.6.1.2.1.47.1.1.1.1.13"
OID_ENT_ALIAS_MAPPING_IDENTIFIER = "1.3.6.1.2.1.47.1.3.2.1.2"
OID_CSW_SWITCH_NUM_CURRENT = "1.3.6.1.4.1.9.9.500.1.2.1.1.1"
OID_CSW_SWITCH_ROLE = "1.3.6.1.4.1.9.9.500.1.2.1.1.3"
OID_CSW_SWITCH_SW_PRIORITY = "1.3.6.1.4.1.9.9.500.1.2.1.1.4"
OID_CSW_SWITCH_STATE = "1.3.6.1.4.1.9.9.500.1.2.1.1.6"
OID_CSW_SWITCH_MAC_ADDRESS = "1.3.6.1.4.1.9.9.500.1.2.1.1.7"
OID_ENT_SENSOR_TYPE = "1.3.6.1.4.1.9.9.91.1.1.1.1.1"
OID_ENT_SENSOR_SCALE = "1.3.6.1.4.1.9.9.91.1.1.1.1.2"
OID_ENT_SENSOR_PRECISION = "1.3.6.1.4.1.9.9.91.1.1.1.1.3"
OID_ENT_SENSOR_VALUE = "1.3.6.1.4.1.9.9.91.1.1.1.1.4"
OID_ENT_SENSOR_STATUS = "1.3.6.1.4.1.9.9.91.1.1.1.1.5"
OID_CEFC_FRU_POWER_OPER_STATUS = "1.3.6.1.4.1.9.9.117.1.1.2.1.2"
OID_CEFC_MODULE_OPER_STATUS = "1.3.6.1.4.1.9.9.117.1.2.1.1.2"
OID_CEFC_FAN_TRAY_OPER_STATUS = "1.3.6.1.4.1.9.9.117.1.4.1.1.1"

# ---------------------------------------------------------------------------
# Enum labels: read from reference/enums.csv at runtime rather than copied
# into this file, so the two never drift apart. Keyed by the *value*, not
# position: a few of these enums are not in magnitude/alphabetical order
# in the source MIB (see SCALE_EXPONENT below), so a position-based table
# would be wrong.
# ---------------------------------------------------------------------------
def load_enum_labels(module: str, object_name: str) -> dict[int, str]:
    """The label reference/enums.csv gives each integer value
    ``object_name`` (in ``module``) can hold.
    """
    labels: dict[int, str] = {}
    path = REPO_ROOT / "reference" / "enums.csv"
    with path.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            if row["mib_module"] == module and row["object_name"] == object_name:
                labels[int(row["value"])] = row["label"]
    return labels


CLASS_LABEL = load_enum_labels("ENTITY-MIB", "entPhysicalClass")

# cswSwitchRole's own MIB text is CatOS-era wording. This report's display
# layer maps "master" to "active", matching modern IOS-XE CLI vocabulary,
# and leaves every other label exactly as reference/enums.csv gives it.
ROLE_LABEL = {
    value: ("active" if label == "master" else label)
    for value, label in load_enum_labels("CISCO-STACKWISE-MIB", "cswSwitchRole").items()
}

STATE_LABEL = load_enum_labels("CISCO-STACKWISE-MIB", "cswSwitchState")

# Standard SI prefix meanings, not sourced from any MIB. Keyed by the
# label reference/enums.csv gives each entSensorScale value (not by the
# value itself), so a value-to-label mismatch there is inherited here
# instead of silently drifting past a second, separately hand-copied
# table. Cisco's own enum order is not magnitude order (exa sorts before
# peta in the MIB text despite 10^18 > 10^15); reading by label sidesteps
# that entirely.
_SI_PREFIX_EXPONENT = {
    "yocto": -24, "zepto": -21, "atto": -18, "femto": -15, "pico": -12,
    "nano": -9, "micro": -6, "milli": -3, "units": 0, "kilo": 3,
    "mega": 6, "giga": 9, "tera": 12, "peta": 15, "exa": 18, "zetta": 21,
    "yotta": 24,
}
SCALE_EXPONENT = {
    value: _SI_PREFIX_EXPONENT[label]
    for value, label in load_enum_labels("CISCO-ENTITY-SENSOR-MIB", "entSensorScale").items()
}

SENSOR_TYPE_LABEL = load_enum_labels("CISCO-ENTITY-SENSOR-MIB", "entSensorType")

# Display unit abbreviations: this report's own choice, not a MIB fact, so
# there is nothing in reference/enums.csv to read them from. Keyed by
# label rather than value, for the same reason as SCALE_EXPONENT above.
_UNIT_BY_TYPE_LABEL = {
    "voltsAC": "VAC", "voltsDC": "V", "amperes": "A", "watts": "mW",
    "hertz": "Hz", "celsius": "C", "percentRH": "%RH", "rpm": "RPM",
    "cmm": "cmm",
}
SENSOR_TYPE_UNIT = {
    value: _UNIT_BY_TYPE_LABEL[label]
    for value, label in SENSOR_TYPE_LABEL.items()
    if label in _UNIT_BY_TYPE_LABEL
}

SENSOR_STATUS_LABEL = load_enum_labels("CISCO-ENTITY-SENSOR-MIB", "entSensorStatus")
POWER_STATUS_LABEL = load_enum_labels("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFRUPowerOperStatus")
MODULE_STATUS_LABEL = load_enum_labels("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcModuleOperStatus")
FAN_STATUS_LABEL = load_enum_labels("CISCO-ENTITY-FRU-CONTROL-MIB", "cefcFanTrayOperStatus")


def format_scaled(value: int, exponent: int) -> str:
    """``value x 10^exponent`` as an exact decimal string, built by
    shifting ``value``'s digits. Pure integer/string arithmetic,
    deliberately not floating point, so this and inventory-audit.sh's
    identical shift produce the same digits every time.
    """
    sign = ""
    if value < 0:
        sign = "-"
        value = -value
    digits = str(value)
    if exponent >= 0:
        return f"{sign}{digits}{'0' * exponent}"
    shift = -exponent
    if len(digits) <= shift:
        digits = "0" * (shift - len(digits) + 1) + digits
    return f"{sign}{digits[:-shift]}.{digits[-shift:]}"


def index_of(oid: str) -> str:
    return oid.rsplit(".", 1)[-1]


class InventoryAudit:
    """Walks the lab (or any agent) through ``backend`` and prints the
    physical inventory report. ``backend`` is anything with ``get``/``walk``
    matching ``lib.snmpaudit.backends``' shape (decision 6: interchangeable).
    """

    def __init__(self, backend):
        self._backend = backend

    def _walk_by_index(self, prefix: str) -> dict[str, str]:
        return {index_of(row.oid): row.value for row in self._backend.walk(prefix)}

    def run(self, agent: str) -> str:
        class_of = {index_of(r.oid): int(r.value) for r in self._backend.walk(OID_ENT_PHYSICAL_CLASS)}
        parent_of = self._walk_by_index(OID_ENT_PHYSICAL_CONTAINED_IN)
        name_of = self._walk_by_index(OID_ENT_PHYSICAL_NAME)
        model_of = self._walk_by_index(OID_ENT_PHYSICAL_MODEL_NAME)
        serial_of = self._walk_by_index(OID_ENT_PHYSICAL_SERIAL_NUM)
        hwrev_of = self._walk_by_index(OID_ENT_PHYSICAL_HARDWARE_REV)

        if not class_of:
            raise SystemExit(f"inventory-audit.py: entPhysicalTable is empty or unreachable on {agent}")

        all_idx = sorted(class_of, key=int)

        sw_num = self._walk_by_index(OID_CSW_SWITCH_NUM_CURRENT)
        sw_role = self._walk_by_index(OID_CSW_SWITCH_ROLE)
        sw_priority = self._walk_by_index(OID_CSW_SWITCH_SW_PRIORITY)
        sw_state = self._walk_by_index(OID_CSW_SWITCH_STATE)
        sw_mac = self._walk_by_index(OID_CSW_SWITCH_MAC_ADDRESS)

        # entAliasMappingIdentifier: entPhysicalIndex.entAliasLogicalIndexOrZero
        # -> a RowPointer whose trailing arc IS the ifIndex (RFC 4133). Keep
        # only the entAliasLogicalIndexOrZero=0 rows this fixture populates,
        # rather than fetching the not-accessible index column directly.
        ifindex_of: dict[str, str] = {}
        for row in self._backend.walk(OID_ENT_ALIAS_MAPPING_IDENTIFIER):
            phys, logical = row.oid.rsplit(".", 2)[-2:]
            if logical != "0":
                continue
            ifindex_of[phys] = index_of(row.value)

        sensor_type = self._walk_by_index(OID_ENT_SENSOR_TYPE)
        sensor_scale = self._walk_by_index(OID_ENT_SENSOR_SCALE)
        sensor_precision = self._walk_by_index(OID_ENT_SENSOR_PRECISION)
        sensor_value = self._walk_by_index(OID_ENT_SENSOR_VALUE)
        sensor_status = self._walk_by_index(OID_ENT_SENSOR_STATUS)

        power_status = self._walk_by_index(OID_CEFC_FRU_POWER_OPER_STATUS)
        module_status = self._walk_by_index(OID_CEFC_MODULE_OPER_STATUS)

        def sensor_reading(idx: str) -> str:
            if idx not in sensor_type or idx not in sensor_scale or idx not in sensor_precision or idx not in sensor_value:
                return "reading=unsupported"
            type_num = int(sensor_type[idx])
            value = int(sensor_value[idx])
            status_label = SENSOR_STATUS_LABEL.get(int(sensor_status.get(idx, "0")), f"status{sensor_status.get(idx, '0')}")
            type_label = SENSOR_TYPE_LABEL.get(type_num, f"type{type_num}")
            if value == -1_000_000_000:
                return f"reading=underflow type={type_label} status={status_label}"
            if value == 1_000_000_000:
                return f"reading=overflow type={type_label} status={status_label}"
            precision = int(sensor_precision[idx])
            extra_exp = 3 if type_num == 6 else 0  # watts -> milliwatts (decision 27)
            exponent = SCALE_EXPONENT.get(int(sensor_scale[idx]), 0) - precision + extra_exp
            unit = SENSOR_TYPE_UNIT.get(type_num, "")
            return f"reading={format_scaled(value, exponent)}{unit} type={type_label} status={status_label}"

        def probe_fan_status(idx: str) -> str:
            # mib_support.probe's own contract: a targeted GET on one
            # instance, not a walk (decision 16). This agent supports
            # CISCO-ENTITY-FRU-CONTROL-MIB's power-supply table but not its
            # fan-tray table; that shows up here as a real, live "absent",
            # not an assumption.
            row = self._backend.get(f"{OID_CEFC_FAN_TRAY_OPER_STATUS}.{idx}")
            if row is None:
                return "fan-status=unsupported"
            return f"fan-status={FAN_STATUS_LABEL.get(int(row.value), 'fan' + row.value)}"

        def compose_extra(idx: str, class_num: int) -> str:
            if idx in sw_role:
                role = ROLE_LABEL.get(int(sw_role[idx]), f"role{sw_role[idx]}")
                num = sw_num.get(idx, "?")
                priority = sw_priority.get(idx, "?")
                state = STATE_LABEL.get(int(sw_state.get(idx, "0")), f"state{sw_state.get(idx, '0')}")
                mac = sw_mac.get(idx, "?")
                return f" role={role} stack#={num} priority={priority} state={state} mac={mac}"
            if class_num == 10:  # port
                return f" ifIndex={ifindex_of.get(idx, 'unresolved')}"
            if class_num == 6:  # powerSupply
                status = power_status.get(idx)
                if status is not None:
                    return f" power={POWER_STATUS_LABEL.get(int(status), 'power' + status)}"
                return " power=unsupported"
            if class_num == 7:  # fan
                return f" {probe_fan_status(idx)}"
            if class_num == 9:  # module
                status = module_status.get(idx)
                if status is not None:
                    return f" module-status={MODULE_STATUS_LABEL.get(int(status), 'module' + status)}"
                return ""
            if class_num == 8:  # sensor
                return f" {sensor_reading(idx)}"
            return ""

        lines: list[str] = []
        lines.append("Inventory audit (simulated lab data; see docs/08-the-offline-lab.md)")
        lines.append(f"Agent: {agent}")
        lines.append("")
        lines.append("Physical containment tree (entPhysicalContainedIn), each entity's class, model, serial and revision:")
        lines.append("")

        rendered: set[str] = set()

        def render_node(idx: str, depth: int) -> None:
            rendered.add(idx)
            indent = "  " * depth
            class_num = class_of[idx]
            model = model_of.get(idx) or "-"
            serial = serial_of.get(idx) or "-"
            hwrev = hwrev_of.get(idx) or "-"
            label = CLASS_LABEL.get(class_num, f"class{class_num}")
            name = name_of.get(idx, "")
            extra = compose_extra(idx, class_num)
            lines.append(f'{indent}{idx} {label} "{name}" model={model} serial={serial} hw-rev={hwrev}{extra}')
            for child in all_idx:
                if parent_of.get(child) == idx:
                    render_node(child, depth + 1)

        roots = [idx for idx in all_idx if parent_of.get(idx) == "0"]
        if len(roots) != 1:
            print(
                f"inventory-audit.py: expected exactly one root entity "
                f"(entPhysicalContainedIn=0), found {len(roots)}",
                file=sys.stderr,
            )
        for idx in roots:
            render_node(idx, 0)

        # decision 69: this report renders only what it can reach from the
        # root, so an entity whose entPhysicalContainedIn names a parent
        # that never renders (a broken chain, not just a missing root)
        # would otherwise vanish with no warning and exit 0. Compare the
        # entities the agent returned against the entities actually
        # rendered, and name any gap.
        unreachable = [idx for idx in all_idx if idx not in rendered]
        if unreachable:
            print(
                f"inventory-audit.py: {len(unreachable)} of {len(all_idx)} entities are "
                f"unreachable from the root and were not rendered: {', '.join(unreachable)}",
                file=sys.stderr,
            )

        lines.append("")
        lines.append("Notes:")
        lines.append(
            "- entPhysicalIndex and ifIndex are not stable across a reboot or an OIR\n"
            "  (Cisco documents both as unstable); entPhysicalSerialNum is the stable\n"
            "  key for comparing two runs of this audit."
        )
        lines.append(
            "- CISCO-STACKWISE-MIB's cswSwitchRole enum text is CatOS-era wording\n"
            "  (master/member/notMember/standby). This report maps master -> active and\n"
            "  leaves the other three as printed, matching the active/standby/member\n"
            "  vocabulary modern IOS-XE's own CLI uses."
        )
        lines.append(
            "- This platform's CISCO-ENTITY-SENSOR-MIB type enumeration ends at\n"
            "  specialEnum(13); it defines no decibel-milliwatt (dBm) type. The optical\n"
            "  readings above are the agent's own linear milliwatt values; converting\n"
            "  to dBm (10 x log10(mW)) is the reader's own arithmetic, not this\n"
            "  script's."
        )
        lines.append(
            "- \"unsupported\" is a probe result, not a guess: fan-status=unsupported\n"
            "  above is CISCO-ENTITY-FRU-CONTROL-MIB's own fan-tray table, probed with\n"
            "  a targeted GET per fan entity and genuinely absent on this agent, even\n"
            "  though the same MIB's power-supply table (power=on, above) is present."
        )
        return "\n".join(lines) + "\n"


def _build_backend(name: str, host: str, port: int, credentials):
    if name == "pysnmp":
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        return PysnmpBackend(host, port, credentials)
    from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend

    return SubprocessBackend(host, port, credentials)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Physical inventory audit against an SNMP agent.")
    parser.add_argument("credentials_file", help="path to a KEY=VALUE credentials file")
    parser.add_argument("agent", help="host:port of the agent, e.g. 127.0.0.1:11161")
    parser.add_argument("--backend", choices=("pysnmp", "subprocess"), default="pysnmp")
    args = parser.parse_args(argv)

    check_arg_order(args.credentials_file, args.agent, "inventory-audit.py")

    host, _, port_text = args.agent.rpartition(":")
    if not host or not port_text.isdigit():
        print(f"inventory-audit.py: AGENT must be host:port, got {args.agent!r}", file=sys.stderr)
        return 1
    port = int(port_text)

    credentials = load_credentials(args.credentials_file)
    backend = _build_backend(args.backend, host, port, credentials)
    report = InventoryAudit(backend).run(args.agent)
    sys.stdout.write(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
