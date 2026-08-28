#!/usr/bin/env python3
"""02-error-counters.py: which ports are actually erroring, and on what.

Usage: 02-error-counters.py CREDENTIALS_FILE AGENT [--backend {subprocess,pysnmp}]
    CREDENTIALS_FILE   a KEY=VALUE credentials file; see
                       lib/snmp_credentials.example and docs/06
    AGENT              host:port of the SNMP agent, e.g. 127.0.0.1:11161

One walk each of IF-MIB's ifInErrors/ifOutErrors/ifInDiscards/
ifOutDiscards (RFC 2863) and EtherLike-MIB's dot3StatsFCSErrors
(RFC 3635), joined on ifIndex -- dot3StatsIndex equals the corresponding
ifIndex on a point-to-point MAC-layer port, so this join needs no
translation table. Only ports with at least one non-zero counter print.
EtherLike-MIB is probed first (decision 16, lib.snmpaudit.mib_support)
and reported unsupported, never blank, if the agent does not implement
it. Every OID below is cited in reference/oids.csv.

Produces the same rows, in the same order, as the shell counterpart,
02-error-counters.sh: tests/test_use_cases_interfaces.sh proves it.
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
OID_IF_IN_ERRORS = "1.3.6.1.2.1.2.2.1.14"
OID_IF_OUT_ERRORS = "1.3.6.1.2.1.2.2.1.20"
OID_IF_IN_DISCARDS = "1.3.6.1.2.1.2.2.1.13"
OID_IF_OUT_DISCARDS = "1.3.6.1.2.1.2.2.1.19"
OID_DOT3_STATS_FCS_ERRORS = "1.3.6.1.2.1.10.7.2.1.3"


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

    check_arg_order(args.credentials_file, args.agent, "02-error-counters.py")

    backend = build_backend(args)

    descr = column(backend.walk(OID_IF_DESCR), OID_IF_DESCR)
    if not descr:
        print(
            f"error-counters: IF-MIB::ifDescr returned nothing from {args.agent} "
            "(unsupported or unreachable)",
            file=sys.stderr,
        )
        return 1

    in_errors = column(backend.walk(OID_IF_IN_ERRORS), OID_IF_IN_ERRORS)
    out_errors = column(backend.walk(OID_IF_OUT_ERRORS), OID_IF_OUT_ERRORS)
    in_discards = column(backend.walk(OID_IF_IN_DISCARDS), OID_IF_IN_DISCARDS)
    out_discards = column(backend.walk(OID_IF_OUT_DISCARDS), OID_IF_OUT_DISCARDS)

    # decision 16: ask the agent, never assume. Probed on the first
    # interface's own instance, the same shape lib.snmpaudit.mib_support
    # documents for a table with no fixed scalar instance to probe.
    first_if_index = next(iter(sorted(descr, key=int)))
    etherlike_state = probe(backend, f"{OID_DOT3_STATS_FCS_ERRORS}.{first_if_index}")
    etherlike_supported = etherlike_state is Support.SUPPORTED
    if etherlike_supported:
        fcs_errors = column(backend.walk(OID_DOT3_STATS_FCS_ERRORS), OID_DOT3_STATS_FCS_ERRORS)
    else:
        fcs_errors = {}
        print(
            "error-counters: EtherLike-MIB::dot3StatsFCSErrors is "
            f"{etherlike_state.value} on this agent; FCS column reports that "
            "instead of a count",
            file=sys.stderr,
        )

    print(
        "ifIndex\tifDescr\tifInErrors\tifOutErrors\tifInDiscards\tifOutDiscards\t"
        "dot3StatsFCSErrors"
    )
    for if_index in sorted(descr, key=int):
        in_err = int(in_errors.get(if_index, "0"))
        out_err = int(out_errors.get(if_index, "0"))
        in_disc = int(in_discards.get(if_index, "0"))
        out_disc = int(out_discards.get(if_index, "0"))
        total = in_err + out_err + in_disc + out_disc
        if etherlike_supported:
            fcs_display = fcs_errors.get(if_index, "0")
            total += int(fcs_display)
        else:
            fcs_display = etherlike_state.value
        if total > 0:
            print(
                f"{if_index}\t{descr[if_index]}\t{in_err}\t{out_err}\t"
                f"{in_disc}\t{out_disc}\t{fcs_display}"
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
