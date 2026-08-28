#!/usr/bin/env bash
# Asserts that the README and the three core teaching documents cover every
# point slice 3 of the plan requires, by name, so a later edit cannot
# quietly delete one without a test noticing.
#
# Each check greps a fixed string out of a specific file. A fixed-string
# match, rather than a loose pattern, means a harmless rewording only trips
# this test if the substance being tested for goes with it.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

fail_count=0

# check FILE PATTERN DESCRIPTION
check() {
  local file="$1" pattern="$2" description="$3"
  if [[ ! -f "$file" ]]; then
    echo "FAIL: $file does not exist ($description)" >&2
    fail_count=$((fail_count + 1))
    return
  fi
  if ! grep -qF -- "$pattern" "$file"; then
    echo "FAIL: $file is missing: $description" >&2
    echo "      (looked for: $pattern)" >&2
    fail_count=$((fail_count + 1))
  fi
}

# --- README.md: orients a newcomer in under a screen ---
readme="README.md"
check "$readme" "## Who this is for" "has a who-it-is-for section"
check "$readme" "## Where to start" "has a where-to-start section"
check "$readme" "network administrators" "names its audience"
check "$readme" "## Where SNMP fits today" "positions SNMP against modern alternatives (decision 13)"
check "$readme" "model-driven telemetry" "names model-driven telemetry by name (decision 13)"
check "$readme" "Traps and informs are out of scope" "states traps/informs are out of scope (decision 13)"

# --- docs/01-what-is-snmp.md: the protocol ---
d1="docs/01-what-is-snmp.md"
check "$d1" "RFC 1157" "cites RFC 1157 for SNMPv1"
check "$d1" "RFC 1901" "cites RFC 1901 for why v2c is not v2"
check "$d1" "RFC 3411" "cites RFC 3411 for the SNMPv3 framework"
check "$d1" "RFC 3418" "cites RFC 3418 for the SNMPv2-MIB"
check "$d1" "trivial authentication" "quotes RFC 1157 section 3.2.5 on cleartext community strings"
check "$d1" "UDP port 161" "states the agent port"
check "$d1" "UDP port 162" "states the trap port"
check "$d1" "non-repeaters" "explains non-repeaters"
check "$d1" "max-repetitions" "explains max-repetitions"
check "$d1" "N + (M x R)" "gives the GETBULK formula from RFC 3416 section 4.2.3"
check "$d1" "lexicographic" "explains walking as lexicographic GetNext order"
check "$d1" "component-wise" "explains OID ordering is component-wise numeric, not string"
check "$d1" "endOfMibView" "names the v2c/v3 walk termination signal"
check "$d1" "noSuchName" "names the v1 walk termination signal"
check "$d1" "RFC 3414" "cites RFC 3414 for USM"
check "$d1" "RFC 3415" "cites RFC 3415 for VACM"

# --- docs/02-what-is-a-mib.md: the schema ---
d2="docs/02-what-is-a-mib.md"
check "$d2" "MODULE-IDENTITY" "explains MODULE-IDENTITY"
check "$d2" "OBJECT-TYPE" "explains OBJECT-TYPE"
check "$d2" "MAX-ACCESS" "explains MAX-ACCESS"
check "$d2" "NOTIFICATION-TYPE" "explains NOTIFICATION-TYPE"
check "$d2" "RFC 1155" "cites RFC 1155 for SMIv1"
check "$d2" "RFC 2578" "cites RFC 2578 for SMIv2"
check "$d2" "RFC 2579" "cites RFC 2579 for TEXTUAL-CONVENTION"
check "$d2" "1.3.6.1.4.1.9" "gives Cisco's IANA enterprise number"
check "$d2" "15 October 2022" "states when ftp.cisco.com was decommissioned"
check "$d2" "github.com/cisco/cisco-mibs" "points at the current fetchable MIB source"
check "$d2" "reference/mib-support-notes.md" "points at why a vendor support list is evidence, not proof"

# --- docs/03-reading-oids-and-tables.md: the hard one ---
d3="docs/03-reading-oids-and-tables.md"
check "$d3" "RFC 2578" "cites RFC 2578"
check "$d3" "§7.7" "cites section 7.7 for index encoding"
check "$d3" "IMPLIED" "explains the IMPLIED keyword"
check "$d3" "four sub-identifiers" "explains IpAddress indexing"
check "$d3" "one per octet" "explains fixed-length OCTET STRING indexing"
check "$d3" "n+1 sub-identifiers" "explains variable-length OCTET STRING indexing"
check "$d3" "00:11:22:33:44:55" "gives the worked MAC address"
check "$d3" ".0.17.34.51.68.85" "gives the decoded instance suffix"
check "$d3" "AUGMENTS" "explains AUGMENTS"
check "$d3" "ifXEntry" "names ifXEntry as the AUGMENTS example"
check "$d3" "Counter32" "explains Counter32"
check "$d3" "Counter64" "explains Counter64"
check "$d3" "Gauge32" "explains Gauge32"
check "$d3" "TimeTicks" "explains TimeTicks"
check "$d3" "125,000,000" "shows the bytes-per-second arithmetic input"
check "$d3" "4,294,967,295" "shows the 32-bit maximum arithmetic input"
check "$d3" "about 34 seconds" "derives the Counter32 wrap time at 1 Gbps"
check "$d3" "about 497 days" "derives the sysUpTime wrap in days"

if [[ $fail_count -gt 0 ]]; then
  echo "" >&2
  echo "$fail_count check(s) failed." >&2
  exit 1
fi

echo "All core teaching-point checks passed."
echo
echo "Running the OID citation checker against the whole repository..."
python3 "$repo_root/tests/check_oid_citations.py" "$repo_root"
