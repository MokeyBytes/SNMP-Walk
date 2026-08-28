#!/usr/bin/env python3
"""Recipe 3: CPU and memory.

CPU: CISCO-PROCESS-MIB's cpmCPUTotal1minRev / cpmCPUTotal5minRev, one row
per cpmCPUTotalIndex (one per RP/stack member; no primary-source join to
entPhysicalIndex was found, so this prints the index CISCO-PROCESS-MIB
itself assigns rather than inventing one).

Memory: this platform's own MIB support list carries both
CISCO-MEMORY-POOL-MIB (older, single-pool-oriented) and
CISCO-ENHANCED-MEMPOOL-MIB (indexed by entPhysicalIndex, so it ties a pool
to a specific stack member). Rather than assume which one a given agent
actually answers (decision 16), this script probes CISCO-MEMORY-POOL-MIB
first and reports it plainly when the agent doesn't implement it, then
reads CISCO-ENHANCED-MEMPOOL-MIB, the one the scout return recommends for
a per-stack-member audit.

See 03-cpu-memory.sh for the same recipe in bash.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _recipe_lib

from lib.snmpaudit.mib_support import Support, probe


def main() -> None:
    args = _recipe_lib.parse_args(
        "CPU and memory: CISCO-PROCESS-MIB, CISCO-ENHANCED-MEMPOOL-MIB "
        "(probing the older CISCO-MEMORY-POOL-MIB first)."
    )
    backend = _recipe_lib.connect(args)

    print(f"CPU and memory for {args.agent}")
    print()
    print("CPU (CISCO-PROCESS-MIB, cpmCPUTotalTable):")
    one_min = _recipe_lib.walk(backend, "1.3.6.1.4.1.9.9.109.1.1.1.1.7")
    five_min = {
        _recipe_lib.index_of(row, "1.3.6.1.4.1.9.9.109.1.1.1.1.8"): row.value
        for row in _recipe_lib.walk(backend, "1.3.6.1.4.1.9.9.109.1.1.1.1.8")
    }
    if not one_min:
        print("  unsupported: agent does not implement cpmCPUTotalTable")
    else:
        for row in one_min:
            idx = _recipe_lib.index_of(row, "1.3.6.1.4.1.9.9.109.1.1.1.1.7")
            five_val = five_min.get(idx, "unavailable")
            print(f"  cpmCPUTotalIndex {idx}: 1-min {row.value}%, 5-min {five_val}%")
    print()

    print("Memory (CISCO-MEMORY-POOL-MIB, the older single-pool MIB):")
    memory_pool_support = probe(backend, "1.3.6.1.4.1.9.9.48.1.1.1.5.1")
    if memory_pool_support == Support.SUPPORTED:
        print(
            "  supported on this agent, but this recipe reads CISCO-ENHANCED-MEMPOOL-MIB"
        )
        print("  below instead, since that one ties each pool to a stack member.")
    else:
        print(
            "  unsupported: agent does not implement CISCO-MEMORY-POOL-MIB "
            "(probe, never assume)"
        )
    print()

    print("Memory (CISCO-ENHANCED-MEMPOOL-MIB, cempMemPoolTable, per stack member):")
    used_rows = _recipe_lib.walk(backend, "1.3.6.1.4.1.9.9.221.1.1.1.1.7")
    free_by_idx = {
        _recipe_lib.index_of(row, "1.3.6.1.4.1.9.9.221.1.1.1.1.8"): row.value
        for row in _recipe_lib.walk(backend, "1.3.6.1.4.1.9.9.221.1.1.1.1.8")
    }
    largest_by_idx = {
        _recipe_lib.index_of(row, "1.3.6.1.4.1.9.9.221.1.1.1.1.9"): row.value
        for row in _recipe_lib.walk(backend, "1.3.6.1.4.1.9.9.221.1.1.1.1.9")
    }
    if not used_rows:
        print("  unsupported: agent does not implement CISCO-ENHANCED-MEMPOOL-MIB either")
    else:
        for row in used_rows:
            idx = _recipe_lib.index_of(row, "1.3.6.1.4.1.9.9.221.1.1.1.1.7")
            phys_idx, _, pool_idx = idx.partition(".")
            used = int(row.value)
            free = int(free_by_idx.get(idx, "0"))
            largest = largest_by_idx.get(idx, "unavailable")
            name = _recipe_lib.get_value(backend, f"1.3.6.1.2.1.47.1.1.1.1.7.{phys_idx}")
            if name is None:
                name = f"entPhysicalIndex {phys_idx}"
            total = used + free
            pct = _recipe_lib.percent_value(used, total, 2)
            print(
                f"  {name} (cempMemPoolIndex {pool_idx}): used {used} bytes, "
                f"free {free} bytes, largest free block {largest} bytes, {pct}% used"
            )
    print()
    print(_recipe_lib.simulated_notice())


if __name__ == "__main__":
    main()
