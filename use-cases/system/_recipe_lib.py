"""Shared helpers for the six recipes in this directory (mirrors
_recipe_lib.sh; docs/06, docs/08).

Imported, never run directly: `import _recipe_lib` after putting this
file's own directory on sys.path, which every recipe script does first.

- ``connect``: turn a recipe's own argv into a ``lib.snmpaudit`` backend,
  defaulting to ``SubprocessBackend`` (decision 50: no package install
  needed) with ``--backend pysnmp`` as the opt-in alternative.
- ``get_value`` / ``walk``: thin wrappers that turn a ``WalkError`` into a
  plain exit rather than a traceback; both backends already bound every
  walk to its own subtree (decision 52) and reject a row that is not a
  strict descendant of it (decision 59), so this file does not repeat that
  check.
- ``probe_populated_column``: whether an optional MIB is implemented,
  decided by a bounded walk of one column it always populates rather than
  a walk of its whole root or a GET on a guessed row instance (decision
  72), mirroring ``_recipe_lib.sh``'s ``snmp_probe_mib`` call against the
  same column.
- ``decode_sys_object_id`` / ``enum_label``: look a value up in
  reference/oids.csv or reference/enums.csv rather than hardcoding a decode
  table, so a recipe can only ever report a product identity or an
  enumeration label this repository has already cited.
- ``sensor_value``: the entSensorValue/Scale/Precision arithmetic, as an
  exact ``Decimal`` shift rather than a float, so this file and
  _recipe_lib.sh's ``recipe_sensor_value`` always agree exactly.
- ``format_ticks``: TimeTicks -> "N day(s), HH:MM:SS", the human form of
  the wrap arithmetic docs/03 derives in full.
- ``percent_value``: an exact count/total percentage, same exact-decimal
  technique as ``sensor_value``, for the memory-pool recipe.
"""

from __future__ import annotations

import argparse
import csv
import re
import sys
from decimal import Decimal
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO_ROOT))

from lib.snmpaudit.backends import Row, WalkError
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit.credentials import CredentialsError, load_credentials

_OIDS_CSV = REPO_ROOT / "reference" / "oids.csv"
_ENUMS_CSV = REPO_ROOT / "reference" / "enums.csv"

# The repository's one calling convention (decision 80): CREDENTIALS_FILE
# AGENT. A copy of scripts/_arg_check.py's identical rule, kept separate
# because nothing under use-cases/ imports across into scripts/.
_AGENT_RE = re.compile(r"^[^\s/]+:[0-9]+$")


def _check_arg_order(credentials_file: str, agent: str, prog: str) -> None:
    if _AGENT_RE.match(credentials_file):
        raise SystemExit(
            f"{prog}: CREDENTIALS_FILE argument {credentials_file!r} looks like AGENT (host:port).\n"
            f"{prog}: arguments are transposed. Usage: {prog} CREDENTIALS_FILE AGENT"
        )
    if not _AGENT_RE.match(agent) and Path(agent).is_file():
        raise SystemExit(
            f"{prog}: AGENT argument {agent!r} names an existing file.\n"
            f"{prog}: arguments are transposed. Usage: {prog} CREDENTIALS_FILE AGENT"
        )


def parse_args(description: str) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument(
        "credentials",
        help="path to a credentials file in the format lib/snmp_common.sh reads",
    )
    parser.add_argument(
        "agent", help="host:port of the SNMP agent, e.g. 127.0.0.1:11161 for the offline lab"
    )
    parser.add_argument(
        "--backend",
        choices=("subprocess", "pysnmp"),
        default="subprocess",
        help="lib.snmpaudit backend to use (default: subprocess; needs no pip install)",
    )
    return parser.parse_args()


def connect(args: argparse.Namespace):
    _check_arg_order(args.credentials, args.agent, Path(sys.argv[0]).name)
    host, sep, port_text = args.agent.rpartition(":")
    if not sep:
        raise SystemExit(f"AGENT must be host:port, got {args.agent!r}")
    try:
        port = int(port_text)
    except ValueError as exc:
        raise SystemExit(f"AGENT port must be numeric, got {args.agent!r}") from exc
    try:
        creds = load_credentials(args.credentials)
    except CredentialsError as exc:
        raise SystemExit(str(exc)) from exc
    if args.backend == "pysnmp":
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        return PysnmpBackend(host, port, creds)
    return SubprocessBackend(host, port, creds)


def get_value(backend, oid: str) -> str | None:
    """The value at ``oid``, or ``None`` if the agent has no such object or
    instance. A request failure (wrong credentials, no response) is not
    caught here and exits the process, the same shape _recipe_lib.sh's
    recipe_get gives a caller: absence and failure are different things,
    and this function only ever reports the former.
    """
    try:
        row = backend.get(oid)
    except WalkError as exc:
        raise SystemExit(str(exc)) from exc
    return row.value if row is not None else None


def walk(backend, base_oid: str) -> list[Row]:
    try:
        return backend.walk(base_oid)
    except WalkError as exc:
        raise SystemExit(str(exc)) from exc


def probe_populated_column(backend, column_oid: str) -> str:
    """"supported" or "unsupported": whether the agent implements the MIB
    that owns ``column_oid``, decided by a bounded walk of one column
    (decision 72), never a walk of an entire MIB root and never a GET on a
    guessed row instance. ``column_oid`` must be a column a MIB, once
    implemented, always carries at least one row for: CISCO-MEMORY-POOL-MIB's
    ciscoMemoryPoolType and CISCO-ENVMON-MIB's ciscoEnvMonSupplyState both
    qualify and are cited in reference/oids.csv. A row's index (which
    ciscoMemoryPoolType value a given platform actually uses, for
    instance) varies and cannot be guessed; walking the column sidesteps
    that entirely. Mirrors _recipe_lib.sh's snmp_probe_mib call against
    the identical column, so both languages use one mechanism and cannot
    disagree by guessing a row index the other one doesn't.
    """
    return "supported" if walk(backend, column_oid) else "unsupported"


def index_of(row: Row, base_oid: str) -> str:
    """``row``'s OID with ``base_oid`` and its separating dot stripped,
    the same INDEX _recipe_lib.sh's recipe_walk prints."""
    prefix = base_oid.strip(".") + "."
    if row.oid.startswith(prefix):
        return row.oid[len(prefix) :]
    return row.oid


def decode_sys_object_id(oid: str) -> str | None:
    """"MIB_MODULE::object_name" for a sysObjectID value reference/oids.csv
    cites under CISCO-PRODUCTS-MIB, or ``None`` if it isn't there: an OID
    this repository's citation table carries no product identity for is
    reported as unrecognised, never guessed at.
    """
    with _OIDS_CSV.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            if row["mib_module"] == "CISCO-PRODUCTS-MIB" and row["numeric_oid"] == oid:
                return f"{row['mib_module']}::{row['object_name']}"
    return None


def enum_label(mib_module: str, object_name: str, value: int | str) -> str:
    """The label reference/enums.csv cites for this exact
    (module, object, value) triple, or "value N (unlabelled)" if it isn't
    there.
    """
    with _ENUMS_CSV.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            if (
                row["mib_module"] == mib_module
                and row["object_name"] == object_name
                and row["value"] == str(value)
            ):
                return row["label"]
    return f"value {value} (unlabelled)"


def sensor_value(raw: int, scale: int, precision: int) -> str:
    """The exact decimal actual_value = raw x 10^scale_exponent x
    10^(-precision), scale_exponent = (scale - 9) * 3. ``places =
    precision - exponent`` is the number of digits to shift the decimal
    point left; when it is negative the correct result is a
    multiplication (shift right), not zero (decision 74: clamping a
    negative ``places`` at zero silently drops that multiplication for
    every scale above units). ``Decimal.scaleb`` is an exact power-of-ten
    shift in either direction, never a float operation, so this always
    agrees with _recipe_lib.sh's recipe_sensor_value on the same input.
    """
    exponent = (scale - 9) * 3
    places = precision - exponent
    value = Decimal(raw).scaleb(-places)
    quantum = Decimal(1).scaleb(-places) if places > 0 else Decimal(1)
    return format(value.quantize(quantum), "f")


def format_ticks(raw: int) -> str:
    """"N day(s), HH:MM:SS", the human form of a TimeTicks reading; see
    docs/03 for the full ~497-day wrap derivation this doesn't repeat.
    """
    total_seconds = raw // 100
    days, rem = divmod(total_seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, seconds = divmod(rem, 60)
    return f"{days} day(s), {hours:02d}:{minutes:02d}:{seconds:02d}"


def percent_value(count: int, total: int, places: int) -> str:
    """An exact count/total percentage, computed the same way
    recipe_sensor_value is: an exact ``Decimal`` shift, so this and
    _recipe_lib.sh's recipe_percent always agree exactly and floating
    point never enters a byte count.
    """
    scaled = count * (10 ** (places + 2)) // total
    return sensor_value(scaled, 9, places)


def simulated_notice() -> str:
    return (
        "This output is from the offline lab (decision 4): a snmpsim fixture, "
        "never a capture from real hardware."
    )
