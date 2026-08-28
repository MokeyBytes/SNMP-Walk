#!/usr/bin/env bash
# Recipe 2: uptime and reboot detection. How long since this device
# restarted, and the caveat a single reading can't get past.
#
# sysUpTime is a TimeTicks: hundredths of a second since the SNMP
# subsystem last reinitialised, wrapping at 2^32 (about 497 days). A
# smaller reading than an earlier poll is the only signal a reboot
# happened, and it is genuinely ambiguous with that wrap: a switch that
# has been up 600 days without a reboot shows a smaller sysUpTime than one
# that has been up a genuine 200 days. This script polls once and can only
# report the raw and human-readable value; it does not claim to detect a
# reboot from a single reading, because it cannot. See docs/03 for the
# full wrap derivation (2^32 / 100 / 86400 ~= 497.1 days) this doesn't
# repeat, and see 02-uptime-reboot.py for the same recipe in Python.
#
# Usage: 02-uptime-reboot.sh CREDENTIALS_FILE AGENT

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_recipe_lib.sh"

recipe_connect "$0" "Uptime and reboot detection: sysUpTime, converted, with the TimeTicks wrap caveat." "$@"

raw="$(recipe_get_value 1.3.6.1.2.1.1.3.0)" || { echo "sysUpTime: agent has no such object" >&2; exit 1; }
human="$(recipe_format_ticks "$raw")"

echo "Uptime for $AGENT"
echo "  sysUpTime (raw):   $raw hundredths of a second"
echo "  sysUpTime (human): $human"
echo
echo "Reboot detection from a single poll: this script cannot tell you whether the"
echo "device rebooted. Only a SMALLER sysUpTime than an earlier poll of the same"
echo "device is a signal of that, and even then it is genuinely ambiguous with the"
echo "~497-day TimeTicks wrap (docs/03): a switch up 600 days with no reboot reads"
echo "a smaller sysUpTime than one genuinely up 200 days. Keep your own poll"
echo "history and compare against it; do not trust one reading in isolation."
echo
recipe_simulated_notice
