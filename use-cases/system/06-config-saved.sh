#!/usr/bin/env bash
# Recipe 6: has the running configuration been written to startup?
#
# CISCO-CONFIG-MAN-MIB's ccmHistoryRunningLastChanged and
# ccmHistoryRunningLastSaved are both TimeTicks, both measured against the
# same sysUpTime clock: LastChanged > LastSaved means a change happened
# after the last save, i.e. there are unsaved changes. Like every TimeTicks
# comparison, this is ambiguous with the ~497-day wrap docs/03 derives in
# full and 02-uptime-reboot.sh spells out for a single reading; this
# script states that caveat rather than ignoring it. See 06-config-saved.py
# for the same recipe in Python.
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
startup_changed_raw="$(recipe_get_value 1.3.6.1.4.1.9.9.43.1.1.3.0)" || startup_changed_raw=""
if [[ -n "$startup_changed_raw" ]]; then
    startup_changed="$startup_changed_raw ($(recipe_format_ticks "$startup_changed_raw") since reinitialisation)"
else
    startup_changed="(not available)"
fi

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
echo "Caveat: this verdict assumes sysUpTime has not wrapped between the change and the"
echo "save it is compared against. ccmHistoryRunningLastChanged and"
echo "ccmHistoryRunningLastSaved are both TimeTicks against the same ~497-day wrap"
echo "(docs/03; 02-uptime-reboot spells out the fuller caveat this doesn't repeat): if"
echo "that wrap happened between the two, LastChanged can read smaller than LastSaved"
echo "even though the change genuinely came later, which would flip this verdict. Keep"
echo "your own poll history on a switch up anywhere near that long; do not trust one"
echo "reading in isolation."
echo
recipe_simulated_notice
