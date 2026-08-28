#!/usr/bin/env python3
"""Recipe 2: uptime and reboot detection. How long since this device
restarted, and the caveat a single reading can't get past.

sysUpTime is a TimeTicks: hundredths of a second since the SNMP subsystem
last reinitialised, wrapping at 2^32 (about 497 days). A smaller reading
than an earlier poll is the only signal a reboot happened, and it is
genuinely ambiguous with that wrap: a switch that has been up 600 days
without a reboot shows a smaller sysUpTime than one that has been up a
genuine 200 days. This script polls once and can only report the raw and
human-readable value; it does not claim to detect a reboot from a single
reading, because it cannot. See docs/03 for the full wrap derivation
(2^32 / 100 / 86400 ~= 497.1 days) this doesn't repeat, and see
02-uptime-reboot.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib


def main() -> None:
    args = _recipe_lib.parse_args(
        "Uptime and reboot detection: sysUpTime, converted, with the TimeTicks wrap caveat."
    )
    backend = _recipe_lib.connect(args)

    raw = _recipe_lib.get_value(backend, "1.3.6.1.2.1.1.3.0")
    if raw is None:
        raise SystemExit("sysUpTime: agent has no such object")
    human = _recipe_lib.format_ticks(int(raw))

    print(f"Uptime for {args.agent}")
    print(f"  sysUpTime (raw):   {raw} hundredths of a second")
    print(f"  sysUpTime (human): {human}")
    print()
    print("Reboot detection from a single poll: this script cannot tell you whether the")
    print("device rebooted. Only a SMALLER sysUpTime than an earlier poll of the same")
    print("device is a signal of that, and even then it is genuinely ambiguous with the")
    print("~497-day TimeTicks wrap (docs/03): a switch up 600 days with no reboot reads")
    print("a smaller sysUpTime than one genuinely up 200 days. Keep your own poll")
    print("history and compare against it; do not trust one reading in isolation.")
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
