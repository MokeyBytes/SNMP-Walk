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

    inventory-audit.py CREDENTIALS_FILE [HOST] [PORT] [--backend {pysnmp,subprocess}]

HOST defaults to $LAB_HOST or 127.0.0.1; PORT defaults to $LAB_PORT or
11161, matching lab/lab.sh's own defaults. ``--backend`` defaults to
``pysnmp`` (lib.snmpaudit.backends.pysnmp_backend.PysnmpBackend); pass
``subprocess`` to use lib.snmpaudit.backends.subprocess_backend.SubprocessBackend
instead, on a host where installing packages is not an option (decision 6).
See "A known backend disagreement", below, before relying on that flag for
anything this script prints from entPhysicalHardwareRev.

scripts/inventory-audit.sh is the same audit in bash; both produce
byte-identical output against the same agent when this script runs with
its default ``pysnmp`` backend (tests/test_inventory_audit.sh).

A known backend disagreement (not fixed by this slice, which does not own
lib/snmpaudit): lib.snmpaudit.backends.subprocess_backend's own
``_looks_like_hex_octets`` treats any quoted, space-free, two-hex-digit
OctetString as a single non-printable byte, because it does not check for
the trailing space net-snmp's own hex-dump format always carries. Against
this lab, entPhysicalHardwareRev "A0" on both Fixed Module rows —
genuinely printable, genuinely two ASCII characters — renders as "A0"
through PysnmpBackend (correct: it inspects the real bytes) and as "a0"
through SubprocessBackend (wrong: it re-derives printability from text
that net-snmp had already rendered as printable). Confirmed live against
this lab; see this slice's build report. This script's default backend
does not have this problem.

Every numeric OID below is a row in reference/oids.csv; see there for
type, index structure and citation.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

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
# Enum labels (reference/enums.csv). Keyed by the *value*, not position: a
# few of these enums are not in magnitude/alphabetical order in the source
# MIB (see SCALE_EXPONENT below), so position-based tables would be wrong.
# ---------------------------------------------------------------------------
CLASS_LABEL = {
    1: "other", 2: "unknown", 3: "chassis", 4: "backplane", 5: "container",
    6: "powerSupply", 7: "fan", 8: "sensor", 9: "module", 10: "port",
    11: "stack", 12: "cpu",
}

ROLE_LABEL = {1: "active", 2: "member", 3: "notMember", 4: "standby"}

STATE_LABEL = {
    1: "waiting", 2: "progressing", 3: "added", 4: "ready", 5: "sdmMismatch",
    6: "verMismatch", 7: "featureMismatch", 8: "newMasterInit",
    9: "provisioned", 10: "invalid", 11: "removed",
}

# entSensorScale (1..17) -> power-of-ten exponent. Cisco's own enum order is
# not magnitude order (exa(14) sorts before peta(15) in the MIB text
# despite 10^18 > 10^15); this table is keyed by the enum's numeric value
# and carries the SI meaning of its label, not its position.
SCALE_EXPONENT = {
    1: -24, 2: -21, 3: -18, 4: -15, 5: -12, 6: -9, 7: -6, 8: -3, 9: 0,
    10: 3, 11: 6, 12: 9, 13: 12, 14: 18, 15: 15, 16: 21, 17: 24,
}

SENSOR_TYPE_LABEL = {
    1: "other", 2: "unknown", 3: "voltsAC", 4: "voltsDC", 5: "amperes",
    6: "watts", 7: "hertz", 8: "celsius", 9: "percentRH", 10: "rpm",
    11: "cmm", 12: "truthvalue", 13: "specialEnum",
}

SENSOR_TYPE_UNIT = {
    3: "VAC", 4: "V", 5: "A", 6: "mW", 7: "Hz", 8: "C", 9: "%RH",
    10: "RPM", 11: "cmm",
}

SENSOR_STATUS_LABEL = {1: "ok", 2: "unavailable", 3: "nonoperational"}

POWER_STATUS_LABEL = {
    1: "offEnvOther", 2: "on", 3: "offAdmin", 4: "offDenied",
    5: "offEnvPower", 6: "offEnvTemp", 7: "offEnvFan", 8: "failed",
    9: "onButFanFail", 10: "offCooling", 11: "offConnectorRating",
    12: "onButInlinePowerFail",
}

MODULE_STATUS_LABEL = {
    1: "unknown", 2: "ok", 3: "disabled", 4: "okButDiagFailed", 5: "boot",
    6: "selfTest", 7: "failed", 8: "missing",
}

FAN_STATUS_LABEL = {1: "unknown", 2: "up", 3: "down", 4: "warning"}


def format_scaled(value: int, exponent: int) -> str:
    """``value x 10^exponent`` as an exact decimal string, built by
    shifting ``value``'s digits — pure integer/string arithmetic,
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

        def render_node(idx: str, depth: int) -> None:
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
    parser.add_argument("credentials_file")
    parser.add_argument("host", nargs="?", default=os.environ.get("LAB_HOST", "127.0.0.1"))
    parser.add_argument("port", nargs="?", type=int, default=int(os.environ.get("LAB_PORT", "11161")))
    parser.add_argument("--backend", choices=("pysnmp", "subprocess"), default="pysnmp")
    args = parser.parse_args(argv)

    credentials = load_credentials(args.credentials_file)
    backend = _build_backend(args.backend, args.host, args.port, credentials)
    agent = f"{args.host}:{args.port}"
    report = InventoryAudit(backend).run(agent)
    sys.stdout.write(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
