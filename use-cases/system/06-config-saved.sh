#!/usr/bin/env bash
# Recipe 6: has the running configuration been written to startup?
#
# CISCO-CONFIG-MAN-MIB's ccmHistoryRunningLastChanged and
# ccmHistoryRunningLastSaved are both TimeTicks, both measured against the
# same sysUpTime clock: LastChanged > LastSaved means a change happened
# after the last save, i.e. there are unsaved changes. See
# 06-config-saved.py for the same recipe in Python.
#
# Usage: 06-config-saved.sh AGENT CREDENTIALS_FILE

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "Config saved: compares ccmHistoryRunningLastChanged against ccmHistoryRunningLastSaved." "$@"

changed="$(recipe_get_value 1.3.6.1.4.1.9.9.43.1.1.1.0)" || {
    echo "ccmHistoryRunningLastChanged: agent has no such object (CISCO-CONFIG-MAN-MIB not implemented here)" >&2
    exit 1
}
saved="$(recipe_get_value 1.3.6.1.4.1.9.9.43.1.1.2.0)" || {
    echo "ccmHistoryRunningLastSaved: agent has no such object (CISCO-CONFIG-MAN-MIB not implemented here)" >&2
    exit 1
}
startup_changed="$(recipe_get_value 1.3.6.1.4.1.9.9.43.1.1.3.0)" || startup_changed="(not available)"

echo "Config-saved check for $AGENT"
echo "  ccmHistoryRunningLastChanged: $changed ($(recipe_format_ticks "$changed") since reinitialisation)"
echo "  ccmHistoryRunningLastSaved:   $saved ($(recipe_format_ticks "$saved") since reinitialisation)"
echo "  ccmHistoryStartupLastChanged: $startup_changed"
echo
if [[ "$changed" -gt "$saved" ]]; then
    echo "  VERDICT: unsaved changes exist. The running config changed after it was last"
    echo "  saved to startup ($changed > $saved). A reload now would lose those changes."
else
    echo "  VERDICT: no unsaved changes detected. The last save happened at or after the"
    echo "  last change ($saved >= $changed)."
fi
echo
recipe_simulated_notice
