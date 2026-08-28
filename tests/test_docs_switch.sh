#!/usr/bin/env bash
# Asserts that docs/04-configuring-the-switch.md carries the three named
# warnings this lesson exists for, and that every item the harvest could
# not confirm against this platform's own configuration guide is labelled
# unverified in the prose rather than presented as settled.
#
# Greps target substance (the mechanism, the command, the stable join key)
# rather than section headings, so a heading rename alone cannot turn a
# red run green. Where a bare token would be satisfied by an unrelated
# quotation nearby (see decision 41), the check instead requires the
# mechanism itself: an ACL actually defined next to the community that
# names it, a read-only posture stated positively rather than inferred
# from the presence of the word "RW", and the exact algorithm the working
# example configures rather than just its name appearing somewhere.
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

check_within_window() {
    # check_within_window "description" "anchor_pattern" "window" "pattern1" ...
    # Finds the first line matching anchor_pattern, then requires every
    # remaining pattern to appear within "window" lines of it. Unlike
    # require_all, this ties the required text to a specific place in the
    # document rather than letting it match anywhere, so a mutation that
    # deletes the mechanism from its block cannot be satisfied by an
    # unrelated occurrence of the same words elsewhere in the file.
    local description="$1" anchor="$2" window="$3"
    shift 3
    local anchor_line
    anchor_line=$(grep -En -- "$anchor" "$doc" | head -1 | cut -d: -f1)
    if [[ -z "$anchor_line" ]]; then
        fail "${description}: anchor pattern not found: ${anchor}"
        return
    fi
    local window_start=$((anchor_line > window ? anchor_line - window : 1))
    local window_end=$((anchor_line + window))
    local pattern
    for pattern in "$@"; do
        if ! sed -n "${window_start},${window_end}p" "$doc" | grep -Eq -- "$pattern"; then
            fail "${description}: '${pattern}' not found within ${window} lines of anchor at line ${anchor_line}"
        fi
    done
}

if [[ ! -f "$doc" ]]; then
    echo "FAIL: ${doc} does not exist" >&2
    exit 1
fi

# --- Warning 1: the stack engine-ID trap -----------------------------------
# Anchored on the placeholder form ("engineID local <...>") rather than the
# bare command, because the bare command also occurs at an incidental aside
# quoting Cisco's own example ("snmp-server engineID local 1234"), which
# would satisfy a bare-command check even if the actual fix were deleted.
require_all "stack engine-ID trap" \
    'lower MAC address' \
    'engineID local <' \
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
    'cleartext' \
    'ip access-list standard'

# The ACL must be defined in the same configuration block as the community
# that names it, not merely be a phrase that occurs somewhere in the file.
# Deleting the ip access-list block and leaving a bare community command
# must fail this check.
check_within_window "v2c community references a defined ACL" \
    'snmp-server community <RO-COMMUNITY-STRING-PLACEHOLDER>' 10 \
    'ip access-list standard' \
    'SNMP-RO-HOSTS'

# --- SNMPv3 group and user syntax -------------------------------------------
require_all "SNMPv3 syntax" \
    'snmp-server group' \
    'snmp-server user'

# --- Operational commands ----------------------------------------------------
require_all "operational commands" \
    'show snmp stats hosts' \
    'clear snmp stats hosts' \
    'snmp mib flash cache'

# --- Read-only posture: assert the mechanism, not a bare token -------------
# A bare check for the string "RW" is satisfied on its own by Cisco's RO/RW
# definition quote, which means the entire closing safety section could be
# deleted and this check would still pass. Require instead the document's
# positive statements of its own read-only posture.
require_all "read-only posture" \
    'RO only' \
    'community string with write access'

# Case-insensitive and tolerant of repeated whitespace, because IOS accepts
# lowercase keywords and multiple spaces between them.
if grep -Eiq -- 'snmp-server[[:space:]]+community[[:space:]]+[^[:space:]]+[[:space:]]+rw\b' "$doc"; then
    fail "read-only posture: a read-write community example is present"
fi

# A v3 group configuring a write view is the SNMPv3-side equivalent of an RW
# community. Excludes the generic "group-name" syntax reference quote, whose
# "write" keyword documents that the option exists rather than using it.
group_write_matches="$(grep -Ei -- 'snmp-server[[:space:]]+group[[:space:]]+[^[:space:]]+[[:space:]]+.*write' "$doc" | grep -v 'group-name' || true)"
if [[ -n "$group_write_matches" ]]; then
    fail "read-only posture: a v3 group configures a write view"
fi

# --- The working authPriv example must use the algorithm ceiling itself ----
# Checking that the string "AES-128" appears anywhere in the document is not
# enough: the prose discussion of the ceiling would still satisfy it even if
# the applied example were changed to aes 256. Anchor on the actual command.
check_within_window "authPriv example configures aes 128" \
    'snmp-server user auditor AUDIT-RO' 3 \
    'aes[[:space:]]+128'

# --- Every harvest-unverified item must carry an explicit label ------------
# The document now labels four items UNVERIFIED: the v2c community+ACL CLI
# (medium-confidence, not shown in the harvested section), the
# "snmp-server view" syntax, the "snmp ifmib ifindex persist" command, and
# the community@vlan / context vlan-<id> per-VLAN MAC-table technique (open
# per decision 15). The opening paragraph names the count, so five total
# occurrences of the label are expected.
unverified_count=$(grep -Ec 'UNVERIFIED' "$doc" || true)
if [[ "$unverified_count" -lt 5 ]]; then
    fail "unverified labelling: found ${unverified_count} UNVERIFIED label(s), need at least 5 (opening summary, v2c community+ACL syntax, view syntax, ifindex persist, per-VLAN technique)"
fi

require_all "unverified items are named" \
    'ip access-list standard' \
    'snmp-server view' \
    'ifmib ifindex persist' \
    'community@vlan' \
    'context vlan-'

# Each labelled item must sit near its own UNVERIFIED label, not just be
# mentioned somewhere in the document.
check_within_window "v2c community+ACL syntax labelling" 'ip access-list standard' 15 'UNVERIFIED'
check_within_window "snmp-server view labelling" 'snmp-server view' 5 'UNVERIFIED'
check_within_window "ifindex persist labelling" 'ifmib ifindex persist' 5 'UNVERIFIED'
check_within_window "per-VLAN technique labelling" 'community@vlan' 5 'UNVERIFIED'

# --- Secrets do not belong in tutorial config -------------------------------
require_all "secrets caveat" \
    'do not belong|secrets? do not|never (paste|commit|use).*(secret|password|community)'

# --- No OID printed anywhere in the doc is uncited --------------------------
# A missing or renamed checker is a failure, not a silent skip: a file the
# checker cannot find is exactly as dangerous as a file it finds and passes
# over without saying so (decision 34's principle).
citation_checker="${repo_root}/tests/check_oid_citations.py"
if [[ ! -f "$citation_checker" ]]; then
    fail "OID citation checker not found at ${citation_checker}"
else
    checker_out="$(mktemp "${TMPDIR:-/tmp}/test_docs_switch_checker.XXXXXX")"
    trap 'rm -f "$checker_out"' EXIT
    if ! python3 "$citation_checker" "$repo_root" >"$checker_out" 2>&1; then
        cat "$checker_out" >&2
        fail "OID citation checker failed against the repository"
    fi
fi

if [[ "$failures" -gt 0 ]]; then
    echo "test_docs_switch.sh: ${failures} check(s) failed" >&2
    exit 1
fi

echo "test_docs_switch.sh: all checks passed"
