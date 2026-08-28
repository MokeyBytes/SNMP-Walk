#!/usr/bin/env bash
# Recipe 3: CPU and memory.
#
# CPU: CISCO-PROCESS-MIB's cpmCPUTotal1minRev / cpmCPUTotal5minRev, one row
# per cpmCPUTotalIndex (one per RP/stack member; no primary-source join to
# entPhysicalIndex was found, so this prints the index CISCO-PROCESS-MIB
# itself assigns rather than inventing one).
#
# Memory: this platform's own MIB support list carries both
# CISCO-MEMORY-POOL-MIB (older, single-pool-oriented) and
# CISCO-ENHANCED-MEMPOOL-MIB (indexed by entPhysicalIndex, so it ties a
# pool to a specific stack member). Rather than assume which one a given
# agent actually answers (decision 16), this script probes
# CISCO-MEMORY-POOL-MIB first and reports it plainly when the agent
# doesn't implement it, then reads CISCO-ENHANCED-MEMPOOL-MIB, the one the
# scout return recommends for a per-stack-member audit.
#
# See 03-cpu-memory.py for the same recipe in Python.
#
# Usage: 03-cpu-memory.sh AGENT CREDENTIALS_FILE

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "CPU and memory: CISCO-PROCESS-MIB, CISCO-ENHANCED-MEMPOOL-MIB (probing the older CISCO-MEMORY-POOL-MIB first)." "$@"

echo "CPU and memory for $AGENT"
echo
echo "CPU (CISCO-PROCESS-MIB, cpmCPUTotalTable):"
one_min="$(recipe_walk 1.3.6.1.4.1.9.9.109.1.1.1.1.7)"
five_min="$(recipe_walk 1.3.6.1.4.1.9.9.109.1.1.1.1.8)"
if [[ -z "$one_min" ]]; then
    echo "  unsupported: agent does not implement cpmCPUTotalTable"
else
    while IFS=' ' read -r idx one_val; do
        [[ -z "$idx" ]] && continue
        five_val="$(printf '%s\n' "$five_min" | awk -v i="$idx" '$1==i{print $2}')"
        echo "  cpmCPUTotalIndex $idx: 1-min ${one_val}%, 5-min ${five_val:-unavailable}%"
    done <<< "$one_min"
fi
echo

echo "Memory (CISCO-MEMORY-POOL-MIB, the older single-pool MIB):"
memory_pool_probe="$(snmp_probe_mib "$AGENT" 1.3.6.1.4.1.9.9.48)"
case "$memory_pool_probe" in
    supported)
        echo "  supported on this agent, but this recipe reads CISCO-ENHANCED-MEMPOOL-MIB"
        echo "  below instead, since that one ties each pool to a stack member."
        ;;
    unsupported)
        echo "  unsupported: agent does not implement CISCO-MEMORY-POOL-MIB (probe, never assume)"
        ;;
    *)
        echo "  $memory_pool_probe: could not determine support (probe result: $memory_pool_probe)"
        ;;
esac
echo

echo "Memory (CISCO-ENHANCED-MEMPOOL-MIB, cempMemPoolTable, per stack member):"
used_rows="$(recipe_walk 1.3.6.1.4.1.9.9.221.1.1.1.1.7)"
free_rows="$(recipe_walk 1.3.6.1.4.1.9.9.221.1.1.1.1.8)"
largest_rows="$(recipe_walk 1.3.6.1.4.1.9.9.221.1.1.1.1.9)"
if [[ -z "$used_rows" ]]; then
    echo "  unsupported: agent does not implement CISCO-ENHANCED-MEMPOOL-MIB either"
else
    while IFS=' ' read -r idx used; do
        [[ -z "$idx" ]] && continue
        phys_idx="${idx%%.*}"
        free="$(printf '%s\n' "$free_rows" | awk -v i="$idx" '$1==i{print $2}')"
        largest="$(printf '%s\n' "$largest_rows" | awk -v i="$idx" '$1==i{print $2}')"
        name="$(recipe_get_value "1.3.6.1.2.1.47.1.1.1.1.7.$phys_idx")" || name="entPhysicalIndex $phys_idx"
        total=$(( used + free ))
        pct="$(recipe_percent "$used" "$total" 2)"
        echo "  $name (cempMemPoolIndex ${idx#*.}): used $used bytes, free $free bytes, largest free block ${largest:-unavailable} bytes, ${pct}% used"
    done <<< "$used_rows"
fi
echo
recipe_simulated_notice
