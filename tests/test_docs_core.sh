#!/usr/bin/env bash
# Asserts that the README and the three core teaching documents cover the
# points slice 3 of the plan requires.
#
# Most checks below are presence checks: a fixed phrase must appear
# somewhere in the file. That is a coverage floor, not proof the teaching
# around it survives an edit; a file reduced to nothing but the literal
# strings these checks search for would still satisfy every one of them.
# The checks after that section close that gap for the claims where it
# matters most. Every computed figure a document prints (the Counter32
# wrap time, the sysUpTime wrap time, the six MAC-address decimal octets)
# is recomputed here from the same inputs the document uses, independently
# of whatever string the document happens to contain, and the result is
# compared against what the document actually prints: corrupt the printed
# figure and these fail, reword the sentence around it and they do not.
# The ordering-rule check requires the rule's affirmative wording, so a
# restatement that negates it fails too. Finally, each owned document must
# clear a minimum word count, so that reducing a file to a bare list of
# grep targets, rather than reducing an individual claim, fails on its own.
#
# A phrase search is done against the file with line breaks collapsed to
# single spaces first, so a phrase split across this repo's hard-wrapped
# lines still matches as one contiguous string.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

fail_count=0

normalize() {
  tr '\n' ' ' <"$1" | tr -s ' '
}

# check FILE PATTERN DESCRIPTION
check() {
  local file="$1" pattern="$2" description="$3"
  if [[ ! -f "$file" ]]; then
    echo "FAIL: $file does not exist ($description)" >&2
    fail_count=$((fail_count + 1))
    return
  fi
  if ! normalize "$file" | grep -qF -- "$pattern"; then
    echo "FAIL: $file is missing: $description" >&2
    echo "      (looked for: $pattern)" >&2
    fail_count=$((fail_count + 1))
  fi
}

# check_regex FILE EXTENDED_REGEX DESCRIPTION
check_regex() {
  local file="$1" pattern="$2" description="$3"
  if [[ ! -f "$file" ]]; then
    echo "FAIL: $file does not exist ($description)" >&2
    fail_count=$((fail_count + 1))
    return
  fi
  if ! normalize "$file" | grep -Eq -- "$pattern"; then
    echo "FAIL: $file is missing: $description" >&2
    echo "      (looked for pattern: $pattern)" >&2
    fail_count=$((fail_count + 1))
  fi
}

# check_absent FILE PATTERN DESCRIPTION
check_absent() {
  local file="$1" pattern="$2" description="$3"
  if [[ ! -f "$file" ]]; then
    return
  fi
  if normalize "$file" | grep -qiF -- "$pattern"; then
    echo "FAIL: $file still contains: $description" >&2
    echo "      (found: $pattern)" >&2
    fail_count=$((fail_count + 1))
  fi
}

# check_min_words FILE MINIMUM DESCRIPTION
check_min_words() {
  local file="$1" minimum="$2" description="$3"
  local count
  if [[ ! -f "$file" ]]; then
    echo "FAIL: $file does not exist ($description)" >&2
    fail_count=$((fail_count + 1))
    return
  fi
  count=$(wc -w <"$file" | tr -d ' ')
  if ((count < minimum)); then
    echo "FAIL: $file has only $count words (fewer than $minimum): $description" >&2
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
check "$readme" "docs/09-installing-on-rhel.md" "links the installation lesson before the walkthroughs assume it"
check "$readme" "dnf" "names dnf as part of the installation path"
check_absent "$readme" "best-documented object model of any option" "an uncited superlative comparing SNMP's object model to YANG/gNMI"
check "$readme" "two roles, reading the same" "states SNMP as two roles (agent, manager) reading a shared schema, not the MIB counted as a third protocol role (S5)"
check_absent "$readme" "three roles" "the retired claim that SNMP is a request/response protocol between three roles, which counted the MIB -- a schema, not a protocol party -- as one of them"

# --- docs/01-what-is-snmp.md: the protocol ---
d1="docs/01-what-is-snmp.md"
check "$d1" "two roles" "states SNMP as two roles (agent, manager) exchanging messages, not the MIB counted as a third protocol role (decision 94)"
check_absent "$d1" "three roles" "the retired claim that SNMP is a request/response protocol between three roles, which counted the MIB -- a schema, not a protocol party -- as one of them (decision 94)"
check "$d1" "RFC 1157" "cites RFC 1157 for SNMPv1"
check "$d1" "RFC 1901" "cites RFC 1901 for why v2c is not v2"
check "$d1" "RFC 1441 §2.6" "cites RFC 1441 section 2.6 for the party-based SNMPv2 security model"
check "$d1" "RFC 3411" "cites RFC 3411 for the SNMPv3 framework"
check "$d1" "RFC 3418" "cites RFC 3418 for the SNMPv2-MIB"
check "$d1" "trivial authentication" "quotes RFC 1157 section 3.2.5 on cleartext community strings"
check "$d1" "UDP port 161" "states the agent port"
check "$d1" "UDP port 162" "states the trap port"
check "$d1" "non-repeaters" "explains non-repeaters"
check "$d1" "max-repetitions" "explains max-repetitions"
check "$d1" "N + (M x R)" "gives the GETBULK formula from RFC 3416 section 4.2.3"
check "$d1" "minimum of the \`non-repeaters\` field" "defines N as the minimum of non-repeaters and the varbind count"
check "$d1" "first lexicographic successor" "states a non-repeater gets GetNext semantics, not a plain GET (RFC 3416 section 4.2.3)"
check "$d1" "sysContact.0" "names the .0 consequence of a non-repeater request on sysUpTime.0"
check "$d1" "lexicographic" "explains walking as lexicographic GetNext order"
check "$d1" "lexicographic means component-wise numeric" "states the ordering rule affirmatively"
check "$d1" "component-wise numeric comparison by definition" "derives the ordering rule from RFC 2578 section 3.5 and RFC 3416 section 4.2.2, rather than calling it a convention"
check "$d1" "endOfMibView" "names the v2c/v3 walk termination signal"
check "$d1" "noSuchName" "names the v1 walk termination signal"
check "$d1" "RFC 3414" "cites RFC 3414 for USM"
check "$d1" "RFC 3415" "cites RFC 3415 for VACM"
check "$d1" "RFC 3411 §3.4.3" "cites RFC 3411 section 3.4.3 for the three security levels"
check "$d1" "SnmpSecurityLevel" "names the SnmpSecurityLevel textual convention (RFC 3411 section 5)"
check "$d1" "RFC 3416 §2.4" "quotes RFC 3416 section 2.4 on the unreliable datagram service"
check "$d1" "unreliable datagram service" "quotes the RFC 3416 section 2.4 sentence on transport reliability"
check "$d1" "RFC 3416 §2.2" "cites RFC 3416 section 2.2, Retransmission of Requests"
check "$d1" "discretion of the application originating the request" "quotes RFC 3416 section 2.2 assigning retry responsibility to the application"
check_absent "$d1" "successive lexicographical entries" "the fabricated RFC 1157 quotation (decision 42)"
check_absent "$d1" "RFC 3414 §2.5 and RFC 3415 §2.2 name three security levels" "the original miscitation of the three security levels"

# --- docs/02-what-is-a-mib.md: the schema ---
d2="docs/02-what-is-a-mib.md"
check "$d2" "MODULE-IDENTITY" "explains MODULE-IDENTITY"
check "$d2" "OBJECT-TYPE" "explains OBJECT-TYPE"
check "$d2" "MAX-ACCESS" "explains MAX-ACCESS"
check "$d2" "NOTIFICATION-TYPE" "explains NOTIFICATION-TYPE"
check "$d2" "RFC 1155" "cites RFC 1155 for SMIv1"
check "$d2" "RFC 2578" "cites RFC 2578 for SMIv2"
check "$d2" "RFC 2579" "cites RFC 2579 for TEXTUAL-CONVENTION"
check "$d2" "internet.mgmt\` (\`1.3.6.1.2\`)" "gives internet.mgmt as 1.3.6.1.2, not 1.3.6.1.2.1"
check "$d2" "internet.mgmt.mib-2" "distinguishes mib-2 (1.3.6.1.2.1) as internet.mgmt.mib-2"
check "$d2" "1.3.6.1.4.1.9" "gives Cisco's IANA enterprise number"
check "$d2" "15 October 2022" "states when ftp.cisco.com was decommissioned"
check "$d2" "github.com/cisco/cisco-mibs" "points at the current fetchable MIB source"
check "$d2" "reference/mib-support-notes.md" "points at why a vendor support list is evidence, not proof"

# --- docs/03-reading-oids-and-tables.md: the hard one ---
d3="docs/03-reading-oids-and-tables.md"
check "$d3" "RFC 2578" "cites RFC 2578"
check "$d3" "§7.7" "cites section 7.7 for index encoding"
check "$d3" "IMPLIED" "explains the IMPLIED keyword"
check "$d3" "three conditions" "states IMPLIED has three restrictions, not two"
check "$d3" "zero length" "states the third IMPLIED restriction: not on a string that might be zero-length"
check "$d3" "four sub-identifiers" "explains IpAddress indexing"
check "$d3" "one per octet" "explains fixed-length OCTET STRING indexing"
check "$d3" "n+1 sub-identifiers" "explains variable-length OCTET STRING indexing"
check "$d3" "00:11:22:33:44:55" "gives the worked MAC address"
check "$d3" "AUGMENTS" "explains AUGMENTS"
check "$d3" "ifXEntry" "names ifXEntry as the AUGMENTS example"
check "$d3" "Counter32" "explains Counter32"
check "$d3" "Counter64" "explains Counter64"
check "$d3" "Gauge32" "explains Gauge32"
check "$d3" "TimeTicks" "explains TimeTicks"
check "$d3" "125,000,000" "shows the bytes-per-second arithmetic input"
check "$d3" "4,294,967,295" "shows the 32-bit maximum arithmetic input"
check "$d3" "faster than 20,000,000 bits/second" "states RFC 2863 section 3.1.6's boundary correctly (faster than, not from)"
check_absent "$d3" "from 20 Mbps up to 650 Mbps support 64-bit octet counters" "the original off-by-one boundary claim"
check_absent "$d3" "sixteen months of uptime and no reload will show a smaller" "the sixteen-months contradiction (497 days is not exceeded by sixteen months)"

if [[ $fail_count -gt 0 ]]; then
  echo "" >&2
  echo "$fail_count presence check(s) failed." >&2
  exit 1
fi

echo "All presence checks passed."
echo

# --- Computed and structural checks (decisions 41 and 43) ---
# These do not trust a string the document happens to contain; each value
# is derived here from the same inputs the document uses, and the document
# is then required to print that independently derived result.

# The Counter32 wrap time at 1 Gbps: 4,294,967,295 / 125,000,000.
counter32_wrap=$(awk 'BEGIN { printf "%.1f", 4294967295 / 125000000 }')
check "$d3" "4,294,967,295 / 125,000,000 ≈ ${counter32_wrap}" \
  "prints the recomputed Counter32 wrap-time division (not a copied figure)"
check_regex "$d3" "(about|roughly|approximately|around) 34 seconds" \
  "states the Counter32 wrap time in seconds, in any of the equivalent phrasings"

# The sysUpTime (TimeTicks) wrap time: 2^32 hundredths of a second, in days.
sysuptime_wrap_days=$(awk 'BEGIN { printf "%.1f", (4294967296 / 100) / 86400 }')
check "$d3" "≈ ${sysuptime_wrap_days}" \
  "prints the recomputed sysUpTime wrap time in days (not a copied figure)"
check_regex "$d3" "(about|roughly|approximately|around) 497 days" \
  "states the sysUpTime wrap time in days, in any of the equivalent phrasings"

# The MAC-address decode table and instance suffix: convert each hex octet
# of 00:11:22:33:44:55 to decimal here, rather than trusting the table.
mac_hex=(00 11 22 33 44 55)
mac_dec=()
for octet in "${mac_hex[@]}"; do
  mac_dec+=("$((16#$octet))")
done
decode_row="| Decimal | ${mac_dec[0]} | ${mac_dec[1]} | ${mac_dec[2]} | ${mac_dec[3]} | ${mac_dec[4]} | ${mac_dec[5]} |"
check "$d3" "$decode_row" \
  "the decode table's six decimal values match the six hex octets, computed here"
decode_suffix=".${mac_dec[0]}.${mac_dec[1]}.${mac_dec[2]}.${mac_dec[3]}.${mac_dec[4]}.${mac_dec[5]}"
check "$d3" "$decode_suffix" \
  "the worked instance suffix matches the same computed octets"

# The ordering rule must be stated as fact, not negated. The exact
# affirmative phrasing below is absent from any negated restatement (e.g.
# "does NOT mean component-wise... it is plain string comparison"), so this
# check fails on a negated rule without a separate absence check.
check "$d1" "lexicographic means component-wise numeric" \
  "states the ordering rule in the affirmative"

# --- Minimum substance per owned document ---
# A file reduced to nothing but the literal strings the checks above
# search for is far shorter than any of these documents actually need to
# be; these floors catch that reduction even where an individual check
# above would not.
check_min_words "$readme" 400 "README retains enough prose to orient a reader, not just headings"
check_min_words "$d1" 1400 "docs/01 retains its teaching prose, not just cited section numbers"
check_min_words "$d2" 600 "docs/02 retains its teaching prose, not just macro names"
check_min_words "$d3" 1000 "docs/03 retains its worked derivations, not just their inputs and results"

if [[ $fail_count -gt 0 ]]; then
  echo "" >&2
  echo "$fail_count computed/structural check(s) failed." >&2
  exit 1
fi

echo "All computed and structural checks passed."
echo
echo "Running the OID citation checker against the whole repository..."
python3 "$repo_root/tests/check_oid_citations.py" "$repo_root"
