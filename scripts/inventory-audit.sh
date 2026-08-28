#!/usr/bin/env bash
# inventory-audit.sh: the physical inventory audit (docs/11-inventory-audit.md).
#
# Reconstructs the physical containment tree from entPhysicalContainedIn
# (ENTITY-MIB, RFC 4133) and prints one line per physical entity, indented
# to its place in the tree, joined with:
#
#   - stack member role, from CISCO-STACKWISE-MIB (mapped to modern
#     active/standby vocabulary; see the NOTES at the end of the report)
#   - transceiver optical/electrical readings, computed from
#     CISCO-ENTITY-SENSOR-MIB's entSensorValue/Scale/Precision, never
#     printed raw
#   - port-to-ifIndex resolution, via entAliasMappingIdentifier
#   - FRU operational status, from CISCO-ENTITY-FRU-CONTROL-MIB, probed
#     rather than assumed (decision 16): this agent supports the MIB's
#     power-supply table but not its fan-tray table, and that is reported
#     as "unsupported", not blank and not invented
#
# Usage: inventory-audit.sh CREDENTIALS_FILE [HOST] [PORT]
#   HOST defaults to $LAB_HOST or 127.0.0.1; PORT defaults to $LAB_PORT or
#   11161, matching lab/lab.sh's own defaults.
#
# scripts/inventory-audit.py is the same audit in Python; both produce
# byte-identical output against the same agent (tests/test_inventory_audit.sh).
#
# Every numeric OID below is a row in reference/oids.csv; see there for
# type, index structure and citation.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "inventory-audit.sh requires bash 4 or newer (associative arrays build the containment tree)." >&2
    echo "This shell is ${BASH_VERSION:-not bash}." >&2
    echo "Run it under bash 4+ instead, for example RHEL's default /bin/bash, or any" >&2
    echo "bash 4+ binary already on this machine: /path/to/bash4+ $0 ..." >&2
    exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/snmp_common.sh"

usage() {
    echo "usage: $(basename "$0") CREDENTIALS_FILE [HOST] [PORT]" >&2
}

CREDS_FILE="${1:-}"
if [[ -z "$CREDS_FILE" ]]; then
    usage
    exit 2
fi
HOST="${2:-${LAB_HOST:-127.0.0.1}}"
PORT="${3:-${LAB_PORT:-11161}}"
AGENT="${HOST}:${PORT}"

snmp_load_credentials "$CREDS_FILE" || exit 1
snmp_build_args
build_status=$?
if [[ "$build_status" -ne 0 ]]; then
    exit "$build_status"
fi

# decision 58: value rendering must not depend on which MIB files happen
# to be installed locally (lab/tools and lib/snmpaudit's SubprocessBackend
# pin the same thing, for the same reason).
export MIBS=""

# ---------------------------------------------------------------------------
# OIDs. Every one is a row in reference/oids.csv.
# ---------------------------------------------------------------------------
OID_ENT_PHYSICAL_CONTAINED_IN="1.3.6.1.2.1.47.1.1.1.1.4"
OID_ENT_PHYSICAL_CLASS="1.3.6.1.2.1.47.1.1.1.1.5"
OID_ENT_PHYSICAL_NAME="1.3.6.1.2.1.47.1.1.1.1.7"
OID_ENT_PHYSICAL_HARDWARE_REV="1.3.6.1.2.1.47.1.1.1.1.8"
OID_ENT_PHYSICAL_SERIAL_NUM="1.3.6.1.2.1.47.1.1.1.1.11"
OID_ENT_PHYSICAL_MODEL_NAME="1.3.6.1.2.1.47.1.1.1.1.13"
OID_ENT_ALIAS_MAPPING_IDENTIFIER="1.3.6.1.2.1.47.1.3.2.1.2"
OID_CSW_SWITCH_NUM_CURRENT="1.3.6.1.4.1.9.9.500.1.2.1.1.1"
OID_CSW_SWITCH_ROLE="1.3.6.1.4.1.9.9.500.1.2.1.1.3"
OID_CSW_SWITCH_SW_PRIORITY="1.3.6.1.4.1.9.9.500.1.2.1.1.4"
OID_CSW_SWITCH_STATE="1.3.6.1.4.1.9.9.500.1.2.1.1.6"
OID_CSW_SWITCH_MAC_ADDRESS="1.3.6.1.4.1.9.9.500.1.2.1.1.7"
OID_ENT_SENSOR_TYPE="1.3.6.1.4.1.9.9.91.1.1.1.1.1"
OID_ENT_SENSOR_SCALE="1.3.6.1.4.1.9.9.91.1.1.1.1.2"
OID_ENT_SENSOR_PRECISION="1.3.6.1.4.1.9.9.91.1.1.1.1.3"
OID_ENT_SENSOR_VALUE="1.3.6.1.4.1.9.9.91.1.1.1.1.4"
OID_ENT_SENSOR_STATUS="1.3.6.1.4.1.9.9.91.1.1.1.1.5"
OID_CEFC_FRU_POWER_OPER_STATUS="1.3.6.1.4.1.9.9.117.1.1.2.1.2"
OID_CEFC_MODULE_OPER_STATUS="1.3.6.1.4.1.9.9.117.1.2.1.1.2"
OID_CEFC_FAN_TRAY_OPER_STATUS="1.3.6.1.4.1.9.9.117.1.4.1.1.1"

# ---------------------------------------------------------------------------
# Rendering: this repository's own pinned OctetString rule (decision 58),
# computed straight from net-snmp's `-Oqnet` text.
#
# `-Oqnet`: q = no "Type: " prefix, n = numeric OIDs, e = enums printed as
# their raw number, t = TimeTicks printed as a raw count. Matches
# lib/snmpaudit/backends/subprocess_backend.py's own pinned flags exactly.
#
# net-snmp prints a printable OctetString as literal quoted text, and a
# non-printable one as quoted, space-separated, uppercase hex pairs with a
# TRAILING SPACE before the closing quote (its own per-byte "%02X " dump
# format). That trailing space is the signal this repository's rendering
# depends on: without checking for it, a printable string that merely
# *looks* like hex — this fixture's own entPhysicalHardwareRev "A0" on
# both Fixed Module rows — is misread as the single non-printable byte
# 0xA0 and rendered as "a0". lib/snmpaudit/backends/subprocess_backend.py's
# own `_looks_like_hex_octets` does not check for the trailing space and
# has exactly this bug (confirmed live against this lab; see this slice's
# build report). This script checks for it, so it renders "A0" correctly.
# ---------------------------------------------------------------------------

inv_looks_like_hex_dump() {
    local s="$1"
    [[ "$s" == *" " ]] || return 1
    local tok
    for tok in $s; do
        [[ "$tok" =~ ^[0-9A-Fa-f][0-9A-Fa-f]$ ]] || return 1
    done
    return 0
}

inv_render_hex_dump() {
    # ASCII text if every byte is printable (32..126), lowercase
    # colon-separated hex otherwise: the same rule
    # backends.render_octets applies to real bytes, applied here to the
    # bytes net-snmp's hex dump names.
    local s="$1" tok dec all_printable=1 out=""
    for tok in $s; do
        dec=$((16#$tok))
        if ((dec < 32 || dec > 126)); then
            all_printable=0
        fi
    done
    if [[ "$all_printable" -eq 1 ]]; then
        local octal_escape
        for tok in $s; do
            dec=$((16#$tok))
            octal_escape="\\$(printf '%03o' "$dec")"
            out+="$(printf '%b' "$octal_escape")"
        done
    else
        for tok in $s; do
            out+="$(printf '%02x' $((16#$tok))):"
        done
        out="${out%:}"
    fi
    printf '%s' "$out"
}

inv_normalise_value() {
    local raw="$1"
    if [[ "${#raw}" -ge 2 && "${raw:0:1}" == '"' && "${raw: -1}" == '"' ]]; then
        local inner="${raw:1:${#raw}-2}"
        if inv_looks_like_hex_dump "$inner"; then
            inv_render_hex_dump "$inner"
        else
            printf '%s' "$inner"
        fi
        return 0
    fi
    if [[ "$raw" =~ ^\.[0-9]+(\.[0-9]+)*$ ]]; then
        printf '%s' "${raw#.}"
        return 0
    fi
    printf '%s' "$raw"
}

# inv_walk PREFIX: prints "OID<TAB>VALUE" for every instance strictly
# beneath PREFIX (decision 59: a walk never returns a row whose OID is not
# a strict descendant of what was asked for, and never returns an absence
# marker as if it were data).
#
# Filters three shapes of net-snmp text, not two: "No Such Instance" and
# "No Such Object" are the documented pair, but this walk also filters
# "No more variables left in this MIB View", net-snmp's own end-of-walk
# marker. Without it, walking a prefix whose last real row is also the
# last populated OID in the *entire* agent tree — cswSwitchMacAddress
# below is exactly that column in this fixture — gets that marker text
# back nine more times, each carrying the last real OID as if it were a
# tenth, eleventh, ... row. `is_strict_descendant`
# (lib/snmpaudit/backends/__init__.py) does not catch this shape: the
# duplicated OID genuinely is a strict descendant of the requested prefix,
# since it repeats the last *real* row's own OID. Confirmed live against
# this lab in both this script and lib/snmpaudit's own SubprocessBackend
# (see this slice's build report) — decision 59's own fix does not close
# this particular shape of the class it names, and this script's own
# filter is the one closing it here.
inv_walk() {
    local prefix="$1" line oid_token value oid
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        oid_token="${line%% *}"
        value="${line#* }"
        oid="${oid_token#.}"
        case "$oid" in
            "$prefix".*) ;;
            *) continue ;;
        esac
        case "$value" in
            *"No Such Instance"* | *"No Such Object"* | *"No more variables left"*) continue ;;
        esac
        printf '%s\t%s\n' "$oid" "$(inv_normalise_value "$value")"
    done < <(snmpbulkwalk "${SNMP_ARGS[@]}" -Oqnet -t 2 -r 1 "$AGENT" "$prefix" 2>/dev/null)
}

# inv_get OID: prints the normalised value of one instance on stdout and
# returns 0, or returns 1 with nothing printed if the agent reports the
# object absent (mib_support.probe's own "ask the agent directly" — this
# is a targeted GET, never a walk, on the object being probed).
inv_get() {
    local oid="$1" out
    out="$(snmpget "${SNMP_ARGS[@]}" -Oqnet -t 2 -r 1 "$AGENT" "$oid" 2>/dev/null)"
    [[ -z "$out" ]] && return 1
    case "$out" in
        *"No Such Instance"* | *"No Such Object"* | *"No more variables left"*) return 1 ;;
    esac
    inv_normalise_value "${out#* }"
    return 0
}

# ---------------------------------------------------------------------------
# Walk the physical entity table.
# ---------------------------------------------------------------------------
declare -A CLASS_OF PARENT_OF NAME_OF MODEL_OF SERIAL_OF HWREV_OF
declare -a ALL_IDX=()

while IFS=$'\t' read -r oid val; do
    idx="${oid##*.}"
    CLASS_OF["$idx"]="$val"
    ALL_IDX+=("$idx")
done < <(inv_walk "$OID_ENT_PHYSICAL_CLASS")

while IFS=$'\t' read -r oid val; do
    PARENT_OF["${oid##*.}"]="$val"
done < <(inv_walk "$OID_ENT_PHYSICAL_CONTAINED_IN")

while IFS=$'\t' read -r oid val; do
    NAME_OF["${oid##*.}"]="$val"
done < <(inv_walk "$OID_ENT_PHYSICAL_NAME")

while IFS=$'\t' read -r oid val; do
    MODEL_OF["${oid##*.}"]="$val"
done < <(inv_walk "$OID_ENT_PHYSICAL_MODEL_NAME")

while IFS=$'\t' read -r oid val; do
    SERIAL_OF["${oid##*.}"]="$val"
done < <(inv_walk "$OID_ENT_PHYSICAL_SERIAL_NUM")

while IFS=$'\t' read -r oid val; do
    HWREV_OF["${oid##*.}"]="$val"
done < <(inv_walk "$OID_ENT_PHYSICAL_HARDWARE_REV")

if [[ "${#ALL_IDX[@]}" -eq 0 ]]; then
    echo "inventory-audit.sh: entPhysicalTable is empty or unreachable on $AGENT" >&2
    exit 1
fi

# Ascending numeric order, both for deterministic sibling ordering in the
# tree and so scripts/inventory-audit.py (which sorts the same way)
# produces byte-identical output.
mapfile -t ALL_IDX < <(printf '%s\n' "${ALL_IDX[@]}" | sort -n)

# ---------------------------------------------------------------------------
# Stack membership: CISCO-STACKWISE-MIB, not the CatOS-era CISCO-STACK-MIB
# (absent from this platform's own support list; see docs/11). cswSwitchRole
# returns master(1)/member(2)/notMember(3)/standby(4); this report maps
# master -> active, matching modern IOS-XE CLI vocabulary, and leaves the
# other three as-is (see NOTES at the end of the report for why).
# ---------------------------------------------------------------------------
declare -A SW_NUM SW_ROLE SW_PRIORITY SW_STATE SW_MAC

while IFS=$'\t' read -r oid val; do SW_NUM["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CSW_SWITCH_NUM_CURRENT")
while IFS=$'\t' read -r oid val; do SW_ROLE["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CSW_SWITCH_ROLE")
while IFS=$'\t' read -r oid val; do SW_PRIORITY["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CSW_SWITCH_SW_PRIORITY")
while IFS=$'\t' read -r oid val; do SW_STATE["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CSW_SWITCH_STATE")
while IFS=$'\t' read -r oid val; do SW_MAC["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CSW_SWITCH_MAC_ADDRESS")

role_label() {
    case "$1" in
        1) printf 'active' ;;
        2) printf 'member' ;;
        3) printf 'notMember' ;;
        4) printf 'standby' ;;
        *) printf 'role%s' "$1" ;;
    esac
}

state_label() {
    case "$1" in
        1) printf 'waiting' ;; 2) printf 'progressing' ;; 3) printf 'added' ;;
        4) printf 'ready' ;; 5) printf 'sdmMismatch' ;; 6) printf 'verMismatch' ;;
        7) printf 'featureMismatch' ;; 8) printf 'newMasterInit' ;;
        9) printf 'provisioned' ;; 10) printf 'invalid' ;; 11) printf 'removed' ;;
        *) printf 'state%s' "$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# entAliasMappingIdentifier: how a physical entity resolves to an ifIndex
# (RFC 4133). Its value is a RowPointer, an OID whose trailing arc IS the
# ifIndex; this walk decodes that arc rather than fetching the not-accessible
# entAliasLogicalIndexOrZero index column directly.
# ---------------------------------------------------------------------------
declare -A IFINDEX_OF
while IFS=$'\t' read -r oid val; do
    # oid is entPhysicalIndex.entAliasLogicalIndexOrZero; keep only the
    # entAliasLogicalIndexOrZero=0 rows this fixture populates.
    logical="${oid##*.}"
    phys="${oid%.*}"
    phys="${phys##*.}"
    [[ "$logical" == "0" ]] || continue
    IFINDEX_OF["$phys"]="${val##*.}"
done < <(inv_walk "$OID_ENT_ALIAS_MAPPING_IDENTIFIER")

# ---------------------------------------------------------------------------
# Transceiver optics and other readings: CISCO-ENTITY-SENSOR-MIB.
# actual_value = entSensorValue x 10^(scale exponent) x 10^(-precision).
# decision 27: this platform's entSensorType enumeration ends at
# specialEnum(13) and defines no dBm type; watts(6) readings are shown in
# milliwatts (the lab's own linear unit), never converted to dBm.
# ---------------------------------------------------------------------------
declare -A SENSOR_TYPE SENSOR_SCALE SENSOR_PRECISION SENSOR_VALUE SENSOR_STATUS

while IFS=$'\t' read -r oid val; do SENSOR_TYPE["${oid##*.}"]="$val"; done < <(inv_walk "$OID_ENT_SENSOR_TYPE")
while IFS=$'\t' read -r oid val; do SENSOR_SCALE["${oid##*.}"]="$val"; done < <(inv_walk "$OID_ENT_SENSOR_SCALE")
while IFS=$'\t' read -r oid val; do SENSOR_PRECISION["${oid##*.}"]="$val"; done < <(inv_walk "$OID_ENT_SENSOR_PRECISION")
while IFS=$'\t' read -r oid val; do SENSOR_VALUE["${oid##*.}"]="$val"; done < <(inv_walk "$OID_ENT_SENSOR_VALUE")
while IFS=$'\t' read -r oid val; do SENSOR_STATUS["${oid##*.}"]="$val"; done < <(inv_walk "$OID_ENT_SENSOR_STATUS")

# entSensorScale (1..17) -> power-of-ten exponent. Cisco's own enum order
# is not magnitude order (exa(14) sorts before peta(15) in the MIB text
# despite 10^18 > 10^15); this table is keyed by the enum's numeric value
# and carries the SI meaning of its label, not its position.
sensor_scale_exponent() {
    case "$1" in
        1) printf -- '-24' ;; 2) printf -- '-21' ;; 3) printf -- '-18' ;;
        4) printf -- '-15' ;; 5) printf -- '-12' ;; 6) printf -- '-9' ;;
        7) printf -- '-6' ;; 8) printf -- '-3' ;; 9) printf '0' ;;
        10) printf '3' ;; 11) printf '6' ;; 12) printf '9' ;;
        13) printf '12' ;; 14) printf '18' ;; 15) printf '15' ;;
        16) printf '21' ;; 17) printf '24' ;;
        *) printf '0' ;;
    esac
}

sensor_type_unit() {
    case "$1" in
        3) printf 'VAC' ;; 4) printf 'V' ;; 5) printf 'A' ;; 6) printf 'mW' ;;
        7) printf 'Hz' ;; 8) printf 'C' ;; 9) printf '%%RH' ;; 10) printf 'RPM' ;;
        11) printf 'cmm' ;; *) printf '' ;;
    esac
}

sensor_type_label() {
    case "$1" in
        1) printf 'other' ;; 2) printf 'unknown' ;; 3) printf 'voltsAC' ;;
        4) printf 'voltsDC' ;; 5) printf 'amperes' ;; 6) printf 'watts' ;;
        7) printf 'hertz' ;; 8) printf 'celsius' ;; 9) printf 'percentRH' ;;
        10) printf 'rpm' ;; 11) printf 'cmm' ;; 12) printf 'truthvalue' ;;
        13) printf 'specialEnum' ;; *) printf 'type%s' "$1" ;;
    esac
}

sensor_status_label() {
    case "$1" in
        1) printf 'ok' ;; 2) printf 'unavailable' ;; 3) printf 'nonoperational' ;;
        *) printf 'status%s' "$1" ;;
    esac
}

inv_repeat_zero() {
    local n="$1" out="" i
    for ((i = 0; i < n; i++)); do out+="0"; done
    printf '%s' "$out"
}

# inv_format_scaled VALUE EXPONENT: VALUE x 10^EXPONENT, as an exact
# decimal string built by shifting VALUE's digits — pure integer/string
# arithmetic, deliberately not floating point, so this and
# inventory-audit.py's identical shift produce the same digits every time.
inv_format_scaled() {
    local value="$1" exponent="$2" sign="" digits shift_n pad int_part frac_part
    if [[ "$value" == -* ]]; then
        sign="-"
        value="${value#-}"
    fi
    digits="$value"
    if ((exponent >= 0)); then
        printf '%s%s%s' "$sign" "$digits" "$(inv_repeat_zero "$exponent")"
        return 0
    fi
    shift_n=$((-exponent))
    if ((${#digits} <= shift_n)); then
        pad=$((shift_n - ${#digits} + 1))
        digits="$(inv_repeat_zero "$pad")${digits}"
    fi
    int_part="${digits:0:${#digits} - shift_n}"
    frac_part="${digits: -shift_n}"
    printf '%s%s.%s' "$sign" "$int_part" "$frac_part"
}

sensor_reading() {
    local idx="$1" type scale precision value exponent extra_exp
    type="${SENSOR_TYPE[$idx]:-}"
    scale="${SENSOR_SCALE[$idx]:-}"
    precision="${SENSOR_PRECISION[$idx]:-}"
    value="${SENSOR_VALUE[$idx]:-}"
    if [[ -z "$type" || -z "$scale" || -z "$precision" || -z "$value" ]]; then
        printf 'reading=unsupported'
        return 0
    fi
    if [[ "$value" == "-1000000000" ]]; then
        printf 'reading=underflow type=%s status=%s' "$(sensor_type_label "$type")" "$(sensor_status_label "${SENSOR_STATUS[$idx]:-0}")"
        return 0
    fi
    if [[ "$value" == "1000000000" ]]; then
        printf 'reading=overflow type=%s status=%s' "$(sensor_type_label "$type")" "$(sensor_status_label "${SENSOR_STATUS[$idx]:-0}")"
        return 0
    fi
    extra_exp=0
    [[ "$type" == "6" ]] && extra_exp=3 # watts -> milliwatts (decision 27)
    exponent=$(($(sensor_scale_exponent "$scale") - precision + extra_exp))
    printf 'reading=%s%s type=%s status=%s' \
        "$(inv_format_scaled "$value" "$exponent")" "$(sensor_type_unit "$type")" \
        "$(sensor_type_label "$type")" "$(sensor_status_label "${SENSOR_STATUS[$idx]:-0}")"
}

# ---------------------------------------------------------------------------
# CISCO-ENTITY-FRU-CONTROL-MIB: power and module operational status,
# walked (this agent populates both tables); fan-tray status is probed per
# entity with a targeted GET, matching mib_support.probe's own "ask the
# agent directly" contract, because this agent's own support for this MIB
# does not extend to the fan-tray table (decision 16 — see NOTES).
# ---------------------------------------------------------------------------
declare -A POWER_STATUS MODULE_STATUS

while IFS=$'\t' read -r oid val; do POWER_STATUS["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CEFC_FRU_POWER_OPER_STATUS")
while IFS=$'\t' read -r oid val; do MODULE_STATUS["${oid##*.}"]="$val"; done < <(inv_walk "$OID_CEFC_MODULE_OPER_STATUS")

power_status_label() {
    case "$1" in
        1) printf 'offEnvOther' ;; 2) printf 'on' ;; 3) printf 'offAdmin' ;;
        4) printf 'offDenied' ;; 5) printf 'offEnvPower' ;; 6) printf 'offEnvTemp' ;;
        7) printf 'offEnvFan' ;; 8) printf 'failed' ;; 9) printf 'onButFanFail' ;;
        10) printf 'offCooling' ;; 11) printf 'offConnectorRating' ;;
        12) printf 'onButInlinePowerFail' ;; *) printf 'power%s' "$1" ;;
    esac
}

module_status_label() {
    case "$1" in
        1) printf 'unknown' ;; 2) printf 'ok' ;; 3) printf 'disabled' ;;
        4) printf 'okButDiagFailed' ;; 5) printf 'boot' ;; 6) printf 'selfTest' ;;
        7) printf 'failed' ;; 8) printf 'missing' ;; *) printf 'module%s' "$1" ;;
    esac
}

fan_status_label() {
    case "$1" in
        1) printf 'unknown' ;; 2) printf 'up' ;; 3) printf 'down' ;;
        4) printf 'warning' ;; *) printf 'fan%s' "$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# Build the "extra" annotation for one entity, joining in whichever of the
# above applies to its class.
# ---------------------------------------------------------------------------
compose_extra() {
    local idx="$1" class="$2" role num pri state mac st fan_st
    if [[ -n "${SW_ROLE[$idx]:-}" ]]; then
        role="$(role_label "${SW_ROLE[$idx]}")"
        num="${SW_NUM[$idx]:-?}"
        pri="${SW_PRIORITY[$idx]:-?}"
        state="$(state_label "${SW_STATE[$idx]:-0}")"
        mac="${SW_MAC[$idx]:-?}"
        printf ' role=%s stack#=%s priority=%s state=%s mac=%s' "$role" "$num" "$pri" "$state" "$mac"
        return 0
    fi
    case "$class" in
        10) # port
            printf ' ifIndex=%s' "${IFINDEX_OF[$idx]:-unresolved}"
            ;;
        6) # powerSupply
            st="${POWER_STATUS[$idx]:-}"
            if [[ -n "$st" ]]; then
                printf ' power=%s' "$(power_status_label "$st")"
            else
                printf ' power=unsupported'
            fi
            ;;
        7) # fan
            if fan_st="$(inv_get "$OID_CEFC_FAN_TRAY_OPER_STATUS.$idx")"; then
                printf ' fan-status=%s' "$(fan_status_label "$fan_st")"
            else
                printf ' fan-status=unsupported'
            fi
            ;;
        9) # module
            st="${MODULE_STATUS[$idx]:-}"
            if [[ -n "$st" ]]; then
                printf ' module-status=%s' "$(module_status_label "$st")"
            fi
            ;;
        8) # sensor
            printf ' %s' "$(sensor_reading "$idx")"
            ;;
        *) ;;
    esac
}

# ---------------------------------------------------------------------------
# Print the tree, depth-first, siblings in ascending entPhysicalIndex order.
# ---------------------------------------------------------------------------
class_label() {
    case "$1" in
        1) printf 'other' ;; 2) printf 'unknown' ;; 3) printf 'chassis' ;;
        4) printf 'backplane' ;; 5) printf 'container' ;; 6) printf 'powerSupply' ;;
        7) printf 'fan' ;; 8) printf 'sensor' ;; 9) printf 'module' ;;
        10) printf 'port' ;; 11) printf 'stack' ;; 12) printf 'cpu' ;;
        *) printf 'class%s' "$1" ;;
    esac
}

print_node() {
    local idx="$1" depth="$2" indent="" i model serial hwrev class
    for ((i = 0; i < depth; i++)); do indent+="  "; done
    class="${CLASS_OF[$idx]:-2}"
    model="${MODEL_OF[$idx]:-}"
    [[ -z "$model" ]] && model="-"
    serial="${SERIAL_OF[$idx]:-}"
    [[ -z "$serial" ]] && serial="-"
    hwrev="${HWREV_OF[$idx]:-}"
    [[ -z "$hwrev" ]] && hwrev="-"
    printf '%s%s %s "%s" model=%s serial=%s hw-rev=%s%s\n' \
        "$indent" "$idx" "$(class_label "$class")" "${NAME_OF[$idx]:-}" \
        "$model" "$serial" "$hwrev" "$(compose_extra "$idx" "$class")"
    local child
    for child in "${ALL_IDX[@]}"; do
        if [[ "${PARENT_OF[$child]:-}" == "$idx" ]]; then
            print_node "$child" "$((depth + 1))"
        fi
    done
}

echo "Inventory audit (simulated lab data; see docs/08-the-offline-lab.md)"
echo "Agent: $AGENT"
echo
echo "Physical containment tree (entPhysicalContainedIn), each entity's class, model, serial and revision:"
echo

root_count=0
for idx in "${ALL_IDX[@]}"; do
    if [[ "${PARENT_OF[$idx]:-}" == "0" ]]; then
        root_count=$((root_count + 1))
        print_node "$idx" 0
    fi
done

if [[ "$root_count" -ne 1 ]]; then
    echo "inventory-audit.sh: expected exactly one root entity (entPhysicalContainedIn=0), found $root_count" >&2
fi

cat <<'NOTES'

Notes:
- entPhysicalIndex and ifIndex are not stable across a reboot or an OIR
  (Cisco documents both as unstable); entPhysicalSerialNum is the stable
  key for comparing two runs of this audit.
- CISCO-STACKWISE-MIB's cswSwitchRole enum text is CatOS-era wording
  (master/member/notMember/standby). This report maps master -> active and
  leaves the other three as printed, matching the active/standby/member
  vocabulary modern IOS-XE's own CLI uses.
- This platform's CISCO-ENTITY-SENSOR-MIB type enumeration ends at
  specialEnum(13); it defines no decibel-milliwatt (dBm) type. The optical
  readings above are the agent's own linear milliwatt values; converting
  to dBm (10 x log10(mW)) is the reader's own arithmetic, not this
  script's.
- "unsupported" is a probe result, not a guess: fan-status=unsupported
  above is CISCO-ENTITY-FRU-CONTROL-MIB's own fan-tray table, probed with
  a targeted GET per fan entity and genuinely absent on this agent, even
  though the same MIB's power-supply table (power=on, above) is present.
NOTES
