#!/usr/bin/env bash
# Fetches named MIB modules from Cisco's own public MIB repository and
# installs them under a local directory, for use as a net-snmp MIBDIRS
# path. See docs/07-mibs-on-your-workstation.md.
#
# This repository vendors no Cisco MIB files: Cisco's repository carries
# no LICENSE file, so nothing from it is committed here (decision 19).
# This script fetches at the reader's own request instead, and every
# file it writes lives under a gitignored directory.
#
# Usage:
#   mibs/fetch-mibs.sh [-d DIR] [--force] MODULE [MODULE...]
#
# Each MODULE is fetched from
#   ${CISCO_MIB_BASE_URL:-https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2}/<MODULE>.my
# checked to actually be MIB source rather than an error page, and
# written to DIR/<MODULE>.my. DIR defaults to mibs/downloaded, next to
# this script.
#
# A MIB module IMPORTS other modules by name, and net-snmp will not
# resolve an object until every module in that chain is present. Fetching
# CISCO-STACKWISE-MIB alone is not enough to resolve cswSwitchRole; see
# the lesson for the chain this repository's own lab needs.
#
# CISCO_MIB_BASE_URL overrides the source; tests/test_mibs.sh points it
# at a local fixture server so the bulk of this script's behaviour is
# tested without reaching the real network.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_URL="${CISCO_MIB_BASE_URL:-https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2}"
DEST_DIR="$SCRIPT_DIR/downloaded"
FORCE=0

# A module name becomes a filesystem path (dest_file, tmp_file), a URL
# component, and the thing we compare the fetched content against. It is
# validated once, here, against this shape, before it becomes any of
# those three things. That is the only guard this script needs: reject
# anything with a '/' or a '.' pair that could walk out of DEST_DIR, and
# anything that could act as a regex metacharacter once compared, before
# a single path is built from it.
MODULE_NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

usage() {
    cat >&2 <<'EOF'
usage: fetch-mibs.sh [-d DIR] [--force] MODULE [MODULE...]

Fetches named MIB modules from Cisco's own public MIB repository and
installs them under DIR (default: mibs/downloaded, next to this script),
for use as a net-snmp MIBDIRS path. Vendors nothing: see
docs/07-mibs-on-your-workstation.md for why, and for which modules a
given lookup needs.

  -d DIR      install directory (default: mibs/downloaded)
  --force     re-download even if the module is already present
  -h, --help  this message

A MODULE is a bare Cisco MIB module name: letters, digits, '.', '_' and
'-', starting with a letter or digit. Anything else is refused before it
ever becomes a path or a URL (exit 3).

Example, the chain CISCO-STACKWISE-MIB needs to resolve on this
repository's lab:
  fetch-mibs.sh CISCO-SMI CISCO-TC ENTITY-MIB CISCO-STACKWISE-MIB
EOF
}

log() {
    printf '%s\n' "$*" >&2
}

# No real Cisco or IETF MIB module name runs anywhere near this long;
# it exists to reject an absurd name before it reaches a filesystem
# call, rather than let mkdir/curl/rm fail on it with their own raw
# "File name too long" noise ahead of this script's own message.
MAX_MODULE_NAME_LEN=64

# Exits 3, distinct from the exit-2 usage errors above it, so a caller
# can tell "you typed this wrong" apart from "this name is not a MIB
# module name and never will be, no matter how you invoke the script".
reject_module_name() {
    local name="$1"
    local why="$2"
    log "fetch-mibs: invalid module name: '$name' - $why"
    usage
    exit 3
}

# Validates one module name against MODULE_NAME_RE and the length cap
# above, and appends it to modules[] once it passes. Called for every
# argument before it becomes a path, a URL, or anything else.
add_module() {
    local name="$1"
    if [[ ! "$name" =~ $MODULE_NAME_RE ]]; then
        reject_module_name "$name" "must match $MODULE_NAME_RE"
    fi
    if [[ "${#name}" -gt "$MAX_MODULE_NAME_LEN" ]]; then
        reject_module_name "$name" "longer than $MAX_MODULE_NAME_LEN characters"
    fi
    modules+=("$name")
}

modules=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d)
            if [[ $# -lt 2 ]]; then
                log "fetch-mibs: -d requires a directory argument"
                usage
                exit 2
            fi
            DEST_DIR="$2"
            shift 2
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                add_module "$1"
                shift
            done
            ;;
        -*)
            log "fetch-mibs: unrecognised option: $1"
            usage
            exit 2
            ;;
        *)
            add_module "$1"
            shift
            ;;
    esac
done

if [[ "${#modules[@]}" -eq 0 ]]; then
    log "fetch-mibs: at least one MODULE name is required"
    usage
    exit 2
fi

if ! command -v curl >/dev/null 2>&1; then
    log "fetch-mibs: curl is required and was not found on PATH"
    exit 1
fi

mkdir -p "$DEST_DIR"

# Fetches one module into DEST_DIR, verifying it before it's kept.
# Returns 0 on success (including "already present, left alone") and 1 on
# any failure, having printed exactly one line explaining which.
fetch_one() {
    local module="$1"
    local dest_file="$DEST_DIR/${module}.my"
    local url="$BASE_URL/${module}.my"

    if [[ "$FORCE" -eq 0 && -s "$dest_file" ]]; then
        log "fetch-mibs: $module already present at $dest_file (use --force to refetch)"
        return 0
    fi

    # Downloaded to a per-module temp file first and only moved into
    # place once verified, so a failed or interrupted fetch never leaves
    # a partial or wrong file at dest_file, and a re-run afterwards finds
    # nothing there to skip.
    local tmp_file="$DEST_DIR/.${module}.download"
    rm -f "$tmp_file"

    local http_code
    local curl_status=0
    http_code="$(curl -sS --max-time 20 -o "$tmp_file" -w '%{http_code}' "$url" 2>/dev/null)" || curl_status=$?

    if [[ "$curl_status" -ne 0 ]]; then
        rm -f "$tmp_file"
        log "fetch-mibs: $module: could not reach $url (curl exit $curl_status) - check network connectivity"
        return 1
    fi

    if [[ "$http_code" != "200" ]]; then
        rm -f "$tmp_file"
        if [[ "$http_code" == "404" ]]; then
            log "fetch-mibs: $module: server returned HTTP 404 for $url - check the module name (case-sensitive)"
        else
            log "fetch-mibs: $module: server returned HTTP $http_code for $url (expected 200)"
        fi
        return 1
    fi

    # A real MIB module opens with "<NAME> DEFINITIONS ::= BEGIN" and
    # closes with a lone "END" line (RFC 2578 §3.2). A 404 page, a rate
    # limit notice, or an HTML error page satisfies neither, so this
    # catches a "successful" download that isn't actually MIB source
    # without depending on Cisco's HTTP status being right every time.
    #
    # The declared name is extracted with a fixed pattern that never
    # embeds $module, then compared to $module with plain string
    # equality. $module is validated (see MODULE_NAME_RE above) but is
    # never turned into part of a regex here, so it can't act as one -
    # a name of "A|" cannot make this accept a body that declares
    # "SOMETHING-ELSE".
    local declared
    declared="$(grep -Em1 '^[[:space:]]*[A-Za-z0-9][A-Za-z0-9._-]*[[:space:]]+DEFINITIONS[[:space:]]*::=[[:space:]]*BEGIN[[:space:]]*$' "$tmp_file" \
        | sed -E 's/^[[:space:]]*([A-Za-z0-9._-]+)[[:space:]].*/\1/')"

    if [[ -z "$declared" ]]; then
        log "fetch-mibs: $module: downloaded content does not look like a MIB module (no '<NAME> DEFINITIONS ::= BEGIN' line) - got an error page or unexpected content from $url"
        rm -f "$tmp_file"
        return 1
    fi

    if [[ "$declared" != "$module" ]]; then
        log "fetch-mibs: $module: downloaded content declares module '$declared', not '$module' - refusing to install content for the wrong module under this name"
        rm -f "$tmp_file"
        return 1
    fi

    if ! grep -Eq "^END[[:space:]]*$" "$tmp_file"; then
        log "fetch-mibs: $module: downloaded content has no closing 'END' line - looks truncated"
        rm -f "$tmp_file"
        return 1
    fi

    mv "$tmp_file" "$dest_file"
    log "fetch-mibs: $module -> $dest_file"
    return 0
}

failures=0
for module in "${modules[@]}"; do
    if ! fetch_one "$module"; then
        failures=$((failures + 1))
    fi
done

if [[ "$failures" -gt 0 ]]; then
    log "fetch-mibs: $failures of ${#modules[@]} module(s) failed"
    exit 1
fi

log "fetch-mibs: point net-snmp at these with, e.g.:"
log "  MIBDIRS=\"+$DEST_DIR\" MIBS=\"+$(IFS=:; echo "${modules[*]}")\" snmpwalk ..."
