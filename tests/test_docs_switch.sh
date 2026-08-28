#!/usr/bin/env bash
# Asserts that docs/04-configuring-the-switch.md carries the three named
# warnings this lesson exists for, and that every item the harvest could
# not confirm against this platform's own configuration guide is labelled
# unverified in the prose rather than presented as settled.
#
# Greps target substance (the mechanism, the command, the stable join key)
# rather than section headings, so a heading rename alone cannot turn a
# red run green.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
doc="${repo_root}/docs/04-configuring-the-switch.md"

failures=0

fail() {
    echo "FAIL: $1" >&2
    failures=$((failures + 1))
}

require_all() {
    # require_all "description" "pattern1" "pattern2" ...
    # Every pattern must appear (grep -E, case-sensitive) or the check fails.
    local description="$1"
    shift
    local pattern
    for pattern in "$@"; do
        if ! grep -Eq -- "$pattern" "$doc"; then
            fail "${description}: missing pattern: ${pattern}"
        fi
    done
}

if [[ ! -f "$doc" ]]; then
    echo "FAIL: ${doc} does not exist" >&2
    exit 1
fi

# --- Warning 1: the stack engine-ID trap -----------------------------------
require_all "stack engine-ID trap" \
    'lower MAC address' \
    'snmp-server engineID local' \
    'RFC ?2274' \
    'before.*v3 user|v3 user.*before'

# --- Warning 2: neither ifIndex nor entPhysicalIndex is a stable key -------
require_all "unstable index warning" \
    'first-come-first-served' \
    'online insertion' \
    'entPhysicalIndex' \
    'serial number' \
    'ifAlias|ifName'

# --- Warning 3: the switch sets the algorithm ceiling ----------------------
require_all "algorithm ceiling warning" \
    'SHA-1' \
    'AES-128' \
    'md5 \| sha' \
    'key.?localisation|key.?localization'

# --- Enabling the agent at all ---------------------------------------------
require_all "enabling the agent" \
    'snmp-server host' \
    'snmp-server user' \
    'snmp-server community' \
    'snmp-server manager' \
    '161' \
    '162'

# --- Default configuration table -------------------------------------------
require_all "default configuration" \
    'Disabled' \
    'Version 1' \
    'noAuthNoPriv'

# --- Read-only v2c with an ACL ----------------------------------------------
require_all "v2c with ACL" \
    'snmp-server community' \
    'cleartext'

# --- SNMPv3 group and user syntax -------------------------------------------
require_all "SNMPv3 syntax" \
    'snmp-server group' \
    'snmp-server user'

# --- Operational commands ----------------------------------------------------
require_all "operational commands" \
    'show snmp stats hosts' \
    'clear snmp stats hosts' \
    'snmp mib flash cache'

# --- Never writes RW ---------------------------------------------------------
require_all "read-only posture" \
    'RW'

if grep -Eq -- 'snmp-server community [^ ]+ RW' "$doc"; then
    fail "read-only posture: an RW community example is present"
fi

# --- Every harvest-unverified item must carry an explicit label ------------
# The harvest marks exactly three things as not confirmed against this
# platform's own configuration guide: the "snmp-server view" syntax, the
# "snmp ifmib ifindex persist" command, and the community@vlan / context
# vlan-<id> per-VLAN MAC-table technique (open per decision 15). Each must
# sit near an explicit UNVERIFIED label, not just be mentioned.
unverified_count=$(grep -Ec 'UNVERIFIED' "$doc" || true)
if [[ "$unverified_count" -lt 3 ]]; then
    fail "unverified labelling: found ${unverified_count} UNVERIFIED label(s), need at least 3 (view syntax, ifindex persist, per-VLAN technique)"
fi

require_all "unverified items are named" \
    'snmp-server view' \
    'ifmib ifindex persist' \
    'community@vlan' \
    'context vlan-'

# Each of those three commands/techniques must appear within a few lines of
# an UNVERIFIED label, not merely somewhere in the document.
check_near_unverified() {
    local description="$1"
    local pattern="$2"
    local line
    line=$(grep -En -- "$pattern" "$doc" | head -1 | cut -d: -f1)
    if [[ -z "$line" ]]; then
        fail "${description}: pattern not found at all: ${pattern}"
        return
    fi
    local window_start=$((line > 5 ? line - 5 : 1))
    local window_end=$((line + 5))
    if ! sed -n "${window_start},${window_end}p" "$doc" | grep -Eq 'UNVERIFIED'; then
        fail "${description}: '${pattern}' at line ${line} has no UNVERIFIED label within 5 lines"
    fi
}

check_near_unverified "snmp-server view labelling" 'snmp-server view'
check_near_unverified "ifindex persist labelling" 'ifmib ifindex persist'
check_near_unverified "per-VLAN technique labelling" 'community@vlan'

# --- Secrets do not belong in tutorial config -------------------------------
require_all "secrets caveat" \
    'do not belong|secrets? do not|never (paste|commit|use).*(secret|password|community)'

# --- No OID printed anywhere in the doc is uncited --------------------------
citation_checker="${repo_root}/tests/check_oid_citations.py"
if [[ -x "$citation_checker" || -f "$citation_checker" ]]; then
    if ! python3 "$citation_checker" "$repo_root" >/tmp/test_docs_switch_checker.out 2>&1; then
        cat /tmp/test_docs_switch_checker.out >&2
        fail "OID citation checker failed against the repository"
    fi
fi

if [[ "$failures" -gt 0 ]]; then
    echo "test_docs_switch.sh: ${failures} check(s) failed" >&2
    exit 1
fi

echo "test_docs_switch.sh: all checks passed"
