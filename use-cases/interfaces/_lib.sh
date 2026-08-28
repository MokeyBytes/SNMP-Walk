#!/usr/bin/env bash
# use-cases/interfaces/_lib.sh: rendering and walk helpers shared by every
# recipe in this directory. Not a recipe itself, and not part of
# lib/snmp_common.sh: that library gives credentials, capability
# detection, MIB probing and error translation (docs/05); this file adds
# only what every recipe here needs on top of it -- turning one net-snmp
# -Oqnet line into the value this repository's tables print, and bounding
# a walk to one column at a time.
#
# Sourced by every *.sh recipe in this directory, after lib/snmp_common.sh
# has already been sourced and AGENT/SNMP_ARGS are set. Exists so all six
# recipes render a value the same way lib/snmpaudit/backends.py's
# render_octets does on the Python side (decision 58) -- ASCII text for a
# printable OctetString, colon-separated lowercase hex otherwise -- and
# bound every walk (decision 52) with the same strict-descendant guard a
# walk needs against running past the end of the agent's tree
# (decision 59), instead of six independent, slowly-diverging copies.
#
# Targets bash 3.2 as well as bash 4+, matching lib/snmp_common.sh: no
# associative arrays, no ${var,,} case-folding, no negative substring
# offsets.

# uc_check_arg_order CREDENTIALS_FILE AGENT PROG: this repository's one
# calling convention (decision 80) is CREDENTIALS_FILE AGENT. Called before
# lib/snmp_common.sh does anything with either argument, so it needs
# neither AGENT nor SNMP_ARGS set yet. A CREDENTIALS_FILE argument shaped
# like host:port, or an AGENT argument naming a file that exists, means the
# two were transposed; this names which, on stderr, rather than reporting
# a bare "credentials file not found" for what is actually a swapped
# argument order. A copy of scripts/_arg_check.sh's identical rule, kept
# separate because nothing under use-cases/ sources across into scripts/.
_UC_AGENT_RE='^[^[:space:]/]+:[0-9]+$'

uc_check_arg_order() {
    local creds="$1" agent_arg="$2" prog="$3"
    if [[ "$creds" =~ $_UC_AGENT_RE ]]; then
        echo "$prog: CREDENTIALS_FILE argument '$creds' looks like AGENT (host:port)." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    if [[ ! "$agent_arg" =~ $_UC_AGENT_RE && -f "$agent_arg" ]]; then
        echo "$prog: AGENT argument '$agent_arg' names an existing file." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    return 0
}

# _uc_hex_octets_to_rendered TOKENS
#   TOKENS: a space-separated list of two-digit hex octets, e.g.
#   "0A 00 00 01" (net-snmp's own fallback rendering for a non-printable
#   OctetString under -Oqnet). Prints decoded ASCII text if every byte is
#   printable (32-126), colon-separated lowercase hex otherwise: the same
#   rule lib/snmpaudit/backends.py's render_octets applies, so a binary
#   value (a packed IPv4 address, a MAC address, a capabilities bitmask)
#   renders identically from either language.
_uc_hex_octets_to_rendered() {
    local tokens="$1" tok dec oct char all_printable=1 out=""
    for tok in $tokens; do
        dec=$((16#$tok))
        if [[ "$dec" -lt 32 || "$dec" -gt 126 ]]; then
            all_printable=0
            break
        fi
    done
    if [[ "$all_printable" -eq 1 ]]; then
        for tok in $tokens; do
            oct="$(printf '%03o' "$((16#$tok))")"
            printf -v char '%b' "\\$oct"
            out="${out}${char}"
        done
        printf '%s' "$out"
    else
        for tok in $tokens; do
            if [[ -n "$out" ]]; then
                out="$out:"
            fi
            out="$out$(printf '%s' "$tok" | tr 'A-F' 'a-f')"
        done
        printf '%s' "$out"
    fi
}

# _uc_render_value RAW
#   RAW: the value net-snmp printed for one varbind under -Oqnet with
#   MIBS="" pinned (this repository's rendering pin, decision 58):
#   already-quoted printable text, a quoted space-separated hex-octet
#   dump for a binary OctetString, a bare leading-dot OID value, or a raw
#   enumerated INTEGER/TimeTicks count that needs no further change.
_uc_render_value() {
    local raw="$1"
    case "$raw" in
        \"*\")
            local inner="${raw#\"}"
            inner="${inner%\"}"
            local trimmed="${inner% }"
            if [[ -z "$trimmed" ]]; then
                printf '%s' "$inner"
                return
            fi
            local looks_hex=1 tok
            for tok in $trimmed; do
                case "$tok" in
                    [0-9A-Fa-f][0-9A-Fa-f]) ;;
                    *)
                        looks_hex=0
                        break
                        ;;
                esac
            done
            if [[ "$looks_hex" -eq 1 ]]; then
                _uc_hex_octets_to_rendered "$trimmed"
            else
                printf '%s' "$inner"
            fi
            ;;
        .[0-9]*)
            printf '%s' "${raw#.}"
            ;;
        *)
            printf '%s' "$raw"
            ;;
    esac
}

# uc_walk_column BASE_OID
#   Bounded walk (decision 52) of exactly one table column: starts at
#   BASE_OID itself, never a table root or mib-2. Prints one
#   "INDEX_SUFFIX<TAB>RENDERED_VALUE" line per row. Every row is required
#   to be a strict descendant of BASE_OID (decision 59) -- longer than
#   it, separated by ".", not merely sharing a numeric prefix -- or it is
#   dropped silently. That rejects one shape net-snmp uses for "nothing
#   more here" outright: an unsupported column's own OID echoed back
#   with "No Such Instance" text is never a descendant of BASE_OID.
#
#   It does not, on its own, reject the other shape: a walk that runs
#   off the end of the agent's *whole* tree partway through a column
#   that does have data. net-snmp then repeats the last real row's OID
#   beside its own "No more variables..." text, and that OID *is* a
#   strict descendant of BASE_OID, so the check above lets it through
#   (decision 64, first fixed in the Python backend, ported here). The
#   message text is the primary signal a row is this fabrication; an
#   OID repeating the immediately preceding one is a second,
#   independent one, in case the exact wording ever differs.
#
#   Assumes every value fits on one net-snmp output line, true of every
#   column walked this way in this directory except
#   vlanTrunkPortVlansEnabled, which 04-trunk-configuration.sh fetches
#   instance by instance instead: net-snmp wraps a value that long across
#   several lines with nothing marking the continuation as such.
_UC_END_OF_VIEW_MARKER="No more variables left in this MIB View"

uc_walk_column() {
    local base_oid="$1" line oid rest suffix last_oid=""
    MIBS="" snmpbulkwalk "${SNMP_ARGS[@]}" -t "${UC_TIMEOUT:-2}" -r "${UC_RETRIES:-2}" \
        -Oqnet "$AGENT" "$base_oid" 2>/dev/null |
        while IFS= read -r line; do
            oid="${line%% *}"
            oid="${oid#.}"
            rest="${line#* }"
            case "$oid" in
                "$base_oid".*)
                    if [[ "$rest" == *"$_UC_END_OF_VIEW_MARKER"* || "$oid" == "$last_oid" ]]; then
                        continue
                    fi
                    suffix="${oid#"$base_oid".}"
                    printf '%s\t%s\n' "$suffix" "$(_uc_render_value "$rest")"
                    last_oid="$oid"
                    ;;
                *) ;;
            esac
        done
}
