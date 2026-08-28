#!/usr/bin/env python3
"""Recipe 6: has the running configuration been written to startup?

CISCO-CONFIG-MAN-MIB's ccmHistoryRunningLastChanged and
ccmHistoryRunningLastSaved are both TimeTicks, both measured against the
same sysUpTime clock: LastChanged > LastSaved means a change happened
after the last save, i.e. there are unsaved changes. See
06-config-saved.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib


def main() -> None:
    args = _recipe_lib.parse_args(
        "Config saved: compares ccmHistoryRunningLastChanged against "
        "ccmHistoryRunningLastSaved."
    )
    backend = _recipe_lib.connect(args)

    changed = _recipe_lib.get_value(backend, "1.3.6.1.4.1.9.9.43.1.1.1.0")
    if changed is None:
        raise SystemExit(
            "ccmHistoryRunningLastChanged: agent has no such object "
            "(CISCO-CONFIG-MAN-MIB not implemented here)"
        )
    saved = _recipe_lib.get_value(backend, "1.3.6.1.4.1.9.9.43.1.1.2.0")
    if saved is None:
        raise SystemExit(
            "ccmHistoryRunningLastSaved: agent has no such object "
            "(CISCO-CONFIG-MAN-MIB not implemented here)"
        )
    startup_changed = _recipe_lib.get_value(backend, "1.3.6.1.4.1.9.9.43.1.1.3.0")
    if startup_changed is None:
        startup_changed = "(not available)"

    changed_i = int(changed)
    saved_i = int(saved)

    print(f"Config-saved check for {args.agent}")
    print(
        f"  ccmHistoryRunningLastChanged: {changed} "
        f"({_recipe_lib.format_ticks(changed_i)} since reinitialisation)"
    )
    print(
        f"  ccmHistoryRunningLastSaved:   {saved} "
        f"({_recipe_lib.format_ticks(saved_i)} since reinitialisation)"
    )
    print(f"  ccmHistoryStartupLastChanged: {startup_changed}")
    print()
    if changed_i > saved_i:
        print(
            "  VERDICT: unsaved changes exist. The running config changed after it was last"
        )
        print(f"  saved to startup ({changed} > {saved}). A reload now would lose those changes.")
    else:
        print(
            "  VERDICT: no unsaved changes detected. The last save happened at or after the"
        )
        print(f"  last change ({saved} >= {changed}).")
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
