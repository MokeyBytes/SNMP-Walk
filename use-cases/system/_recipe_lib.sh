#!/usr/bin/env bash
# Shared helpers for the six recipes in this directory. Sourced, not
# executed: `. "$(dirname "$0")/_recipe_lib.sh"`.
#
# Every recipe answers one operational question with one theme of walks
# and gets against a live agent (docs/05, docs/08). This file holds what
# these recipes share: argument parsing and connecting (every recipe),
# bounded gets and walks (every recipe), and a handful of lookup and
# arithmetic helpers that some recipes call once and others call more than
# once, kept here regardless, because their job is to make this file and
# _recipe_lib.py agree exactly on the same input, not to save typing:
#
#   - argument parsing and connecting through lib/snmp_common.sh
#   - recipe_get / recipe_walk: a bounded get and a bounded walk, enforcing
#     the same rule lib/snmpaudit's own backends enforce (decision 52:
#     every walk is bounded to its own subtree; decision 59: a returned row
#     that is not a strict descendant of the requested prefix, such as
#     net-snmp's own end-of-view text carrying the last real OID it saw, is
#     dropped rather than trusted)
#   - recipe_decode_sys_object_id / recipe_enum_label: look a value up in
#     reference/oids.csv or reference/enums.csv rather than hardcoding a
#     decode table, so a recipe can only ever report a product identity or
#     an enumeration label this repository has already cited
#   - recipe_sensor_value: the entSensorValue/Scale/Precision arithmetic
#     (docs/11 territory, cited in reference/oids.csv's entSensorValue row),
#     done as an exact decimal-point shift on the integer digits rather
#     than floating point, so this file and _recipe_lib.py always print the
#     identical string for the identical reading
#   - recipe_format_ticks: TimeTicks -> "N day(s), HH:MM:SS", the human
#     form of the wrap arithmetic docs/03 derives in full
#   - recipe_percent: an exact count/total percentage, same exact-decimal
#     technique as recipe_sensor_value, for the memory-pool recipe
#
# Targets bash 3.2 as well as bash 4+, the same constraint
# lib/snmp_common.sh documents: no associative arrays, no ${var,,}, no
# negative substring offsets. Nothing here sets shell options, for the same
# reason lib/snmp_common.sh doesn't: a sourced file changing its caller's
# options out from under it is worse than a caller checking a return code.

RECIPE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$RECIPE_LIB_DIR/../.." && pwd)"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/snmp_common.sh"

recipe_usage() {
    local prog="$1" description="$2"
    cat >&2 <<USAGE
Usage: $prog CREDENTIALS_FILE AGENT

  CREDENTIALS_FILE     path to a credentials file in the format
                       lib/snmp_common.sh reads (see
                       lib/snmp_credentials.example).
  AGENT               host:port of the SNMP agent, e.g. 127.0.0.1:11161 for
                       the offline lab, or a real switch's address:161.

$description
USAGE
    exit 2
}

# _recipe_check_arg_order CREDENTIALS_FILE AGENT PROG: this repository's one
# calling convention (decision 80) is CREDENTIALS_FILE AGENT. A
# CREDENTIALS_FILE argument shaped like host:port, or an AGENT argument
# naming a file that exists, means the two were transposed; this names
# which, on stderr, rather than reporting a bare "credentials file not
# found" for what is actually a swapped argument order. A copy of
# scripts/_arg_check.sh's identical rule, kept separate because nothing
# under use-cases/ sources across into scripts/.
_RECIPE_AGENT_RE='^[^[:space:]/]+:[0-9]+$'

_recipe_check_arg_order() {
    local creds="$1" agent="$2" prog="$3"
    if [[ "$creds" =~ $_RECIPE_AGENT_RE ]]; then
        echo "$prog: CREDENTIALS_FILE argument '$creds' looks like AGENT (host:port)." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    if [[ ! "$agent" =~ $_RECIPE_AGENT_RE && -f "$agent" ]]; then
        echo "$prog: AGENT argument '$agent' names an existing file." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    return 0
}

recipe_connect() {
    # $1 = prog name (for usage), $2 = description, remaining args = the
    # recipe's own argv. Sets AGENT and, via lib/snmp_common.sh, SNMP_ARGS,
    # ready to splice into snmpget/snmpbulkwalk. Exits (never returns) on a
    # usage, credentials, or client-capability problem, having already
    # printed why.
    local prog="$1" description="$2"
    shift 2
    if [[ $# -ne 2 ]]; then
        recipe_usage "$prog" "$description"
    fi
    if ! _recipe_check_arg_order "$1" "$2" "$prog"; then
        exit 2
    fi
    AGENT="$2"
    if ! snmp_load_credentials "$1"; then
        exit 1
    fi
    if ! snmp_build_args; then
        exit 1
    fi
}

_recipe_normalize_value() {
    # Turns one of net-snmp's -Oqnet value renderings into this
    # repository's pinned form (decision 58): strip the quotes net-snmp
    # puts around every OctetString; strip the leading dot net-snmp always
    # prints in front of an OID-valued object (e.g. sysObjectID's value).
    # Anything else (a raw enumerated INTEGER, a raw TimeTicks count,
    # already pinned by -Oe/-Ot) passes through unchanged.
    #
    # No field any of these six recipes reads is a binary (non-printable)
    # OctetString, so unlike lib/snmpaudit/backends/subprocess_backend.py's
    # _normalise_cli_value, this has no hex-octet decode path: that
    # decode's own pinned rendering (decision 58) is already covered by
    # lib/snmpaudit's tests, and a copy here that no recipe ever exercises
    # would be a second, untested place for the same rule to drift.
    local raw="$1" inner
    case "$raw" in
        '"'*'"')
            inner="${raw#\"}"
            inner="${inner%\"}"
            printf '%s' "$inner"
            ;;
        .[0-9]*)
            printf '%s' "${raw#.}"
            ;;
        *)
            printf '%s' "$raw"
            ;;
    esac
}

recipe_get() {
    # $1 = OID (instance suffix included, e.g. the trailing .0 for a
    # scalar). Prints "OID VALUE" with the value normalised per
    # _recipe_normalize_value. Returns 1, printing nothing, if the agent
    # answered No Such Object / No Such Instance, or if the request itself
    # failed (wrong credentials, no response): a caller that needs to tell
    # those two apart uses snmp_probe_mib or snmp_translate_error directly
    # instead.
    local oid="$1" out status raw_oid raw_value
    # -Oqnet pins rendering the same way lib/snmpaudit's SubprocessBackend
    # does (decision 58): q drops the "=" and type tag, n keeps the OID
    # numeric, e prints an enumerated INTEGER as its raw number, t prints
    # TimeTicks as a raw hundredths-of-a-second count. Without -Ot,
    # sysUpTime prints "14:6:56:07.89" instead of "123456789", and this
    # recipe's own arithmetic needs the raw count.
    out="$(snmpget "${SNMP_ARGS[@]}" -Oqnet "$AGENT" "$oid" 2>&1)"
    status=$?
    if [[ "$status" -ne 0 ]]; then
        return 1
    fi
    case "$out" in
        *"No Such Object"* | *"No Such Instance"*) return 1 ;;
    esac
    raw_oid="${out%% *}"
    raw_oid="${raw_oid#.}"
    raw_value="${out#* }"
    printf '%s %s\n' "$raw_oid" "$(_recipe_normalize_value "$raw_value")"
}

recipe_get_value() {
    # $1 = OID. Prints only the value. Returns 1, printing nothing, under
    # the same conditions as recipe_get.
    local line
    line="$(recipe_get "$1")" || return 1
    printf '%s\n' "${line#* }"
}

recipe_walk() {
    # $1 = base OID. Prints one "INDEX VALUE" line per row beneath it, in
    # the order the agent returned them, INDEX being the row's OID with
    # the base prefix and its separating dot stripped, VALUE normalised per
    # _recipe_normalize_value. Prints nothing (not an error) if the base is
    # unimplemented; a caller that must tell "implemented, no rows" apart
    # from "not implemented at all" uses snmp_probe_mib first.
    local base="$1" line oid value
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        case "$line" in
            *"No Such Object"* | *"No Such Instance"*) continue ;;
        esac
        oid="${line%% *}"
        oid="${oid#.}"
        case "$oid" in
            "$base".*) ;;
            *) continue ;;
        esac
        value="${line#* }"
        printf '%s %s\n' "${oid#"$base".}" "$(_recipe_normalize_value "$value")"
    done < <(snmpbulkwalk "${SNMP_ARGS[@]}" -Oqnet "$AGENT" "$base" 2>/dev/null)
}

recipe_decode_sys_object_id() {
    # $1 = a sysObjectID value, numeric, no leading dot. Prints
    # "MIB_MODULE::object_name" when reference/oids.csv cites this exact
    # OID under CISCO-PRODUCTS-MIB. Prints nothing and returns 1 otherwise:
    # a sysObjectID this repository's citation table carries no product
    # identity for is reported as unrecognised, never guessed at.
    awk -F, -v oid="$1" '
        $1 == "CISCO-PRODUCTS-MIB" && $3 == oid { print $1 "::" $2; found=1; exit }
        END { exit !found }
    ' "$REPO_ROOT/reference/oids.csv"
}

recipe_enum_label() {
    # $1 = MIB module, $2 = object name, $3 = integer value. Prints the
    # label reference/enums.csv cites for that exact triple, or
    # "value N (unlabelled)" if it isn't there.
    local mib="$1" object="$2" value="$3" label
    label="$(awk -F, -v m="$mib" -v o="$object" -v v="$value" \
        '$1 == m && $2 == o && $3 == v { print $4; exit }' \
        "$REPO_ROOT/reference/enums.csv")"
    if [[ -z "$label" ]]; then
        printf 'value %s (unlabelled)' "$value"
    else
        printf '%s' "$label"
    fi
}

recipe_sensor_value() {
    # $1 = raw entSensorValue (integer, may be negative)
    # $2 = entSensorScale (1-17: yocto..yotta, units=9; CISCO-ENTITY-SENSOR-MIB,
    #      cited in reference/oids.csv's entSensorScale row)
    # $3 = entSensorPrecision (integer, may be negative, e.g. the watts(6)
    #      branch of 05-optics deriving milliwatts by passing precision - 3)
    #
    # Prints the exact decimal actual_value = raw x 10^scale_exponent x
    # 10^(-precision), where scale_exponent = (scale - 9) * 3 (yocto=1 ->
    # -24, milli=8 -> -3, units=9 -> 0, yotta=17 -> 24). places =
    # precision - exponent is the number of digits to shift the decimal
    # point left; when it is negative the correct result is a
    # multiplication (shift right, appending zeros), not zero (decision
    # 74: clamping a negative places at zero silently drops that
    # multiplication for every scale above units). Computed as a
    # decimal-point shift on the integer digits, never floating point, so
    # this and _recipe_lib.py's sensor_value always agree exactly.
    local raw="$1" scale="$2" precision="$3"
    local exponent=$(( (scale - 9) * 3 ))
    local places=$(( precision - exponent ))
    local neg=0
    if [[ "$raw" -lt 0 ]]; then
        neg=1
        raw=$(( -raw ))
    fi
    local digits="$raw"
    if [[ "$places" -lt 0 ]]; then
        local zeros=$(( -places )) i=0
        while [[ "$i" -lt "$zeros" ]]; do
            digits="${digits}0"
            i=$(( i + 1 ))
        done
        # Strip the leading zeros a zero raw value picks up from the
        # append above (e.g. "0" + "000" = "0000"), keeping one digit.
        while [[ "${#digits}" -gt 1 && "${digits:0:1}" == "0" ]]; do
            digits="${digits#0}"
        done
        places=0
    fi
    while [[ "${#digits}" -le "$places" ]]; do
        digits="0$digits"
    done
    local result split
    if [[ "$places" -gt 0 ]]; then
        split=$(( ${#digits} - places ))
        result="${digits:0:split}.${digits:split}"
    else
        result="$digits"
    fi
    if [[ "$neg" -eq 1 ]]; then
        result="-$result"
    fi
    printf '%s' "$result"
}

recipe_format_ticks() {
    # $1 = TimeTicks raw value, hundredths of a second. Prints
    # "N day(s), HH:MM:SS", the human form of the exact same wrap
    # arithmetic docs/03 derives; see docs/03 for the 497-day figure this
    # doesn't repeat.
    local raw="$1" total_seconds days hours minutes seconds
    total_seconds=$(( raw / 100 ))
    days=$(( total_seconds / 86400 ))
    hours=$(( (total_seconds % 86400) / 3600 ))
    minutes=$(( (total_seconds % 3600) / 60 ))
    seconds=$(( total_seconds % 60 ))
    printf '%d day(s), %02d:%02d:%02d' "$days" "$hours" "$minutes" "$seconds"
}

recipe_percent() {
    # $1 = a count, $2 = the total it is a fraction of, $3 = decimal places
    # wanted. Prints an exact percentage (count / total x 100), computed
    # through the same integer decimal-point-shift technique as
    # recipe_sensor_value, so this and _recipe_lib.py's percent_value
    # always agree exactly, and floating point never enters a byte count.
    local count="$1" total="$2" places="$3" scaled
    scaled=$(( count * (10 ** (places + 2)) / total ))
    recipe_sensor_value "$scaled" 9 "$places"
}

recipe_simulated_notice() {
    printf 'This output is from the offline lab (decision 4): a snmpsim fixture, never a capture from real hardware.\n'
}
