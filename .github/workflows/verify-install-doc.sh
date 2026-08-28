#!/usr/bin/env bash
# Verifies the facts docs/09-installing-on-rhel.md publishes against what
# this container -- the actual RHEL/UBI image the workflow is running
# inside -- reports for itself, rather than trusting them as unchecked
# transcription (P2, this slice's review round). Each value is read
# straight out of the document and compared to a live measurement, the
# same shape tests/test_mibs.sh:428-446 already applies to that document's
# MIB-file count. A value this container genuinely cannot measure is
# skipped and named, never assumed to match.
#
# Usage: verify-install-doc.sh REPO_ROOT
#
# Exits non-zero, naming every divergence, if any checked value in the
# document does not match what this host actually reports. Also exits
# non-zero -- NO_MODE_EXIT_CODE, distinct from an ordinary mismatch's 1 --
# when this host offers no mode to check at all (CONTEXT.md: "A check that
# reports success having examined nothing is a failed check, not a
# passing one"; this script used to exit 0 in exactly that case, until
# S3, this slice's review round). tests/test_docs_install.sh is the one
# other caller of this same implementation (P2): it treats
# NO_MODE_EXIT_CODE as a stated skip for a non-RHEL developer machine,
# and anything else nonzero as the genuine failure it is.
#
# VERIFY_INSTALL_RHEL_MAJOR, if set, overrides the RHEL major version
# this script would otherwise read from /etc/os-release. Exists so
# tests/test_docs_install.sh can exercise the "found a mode, but this
# document's own extraction patterns matched nothing in it" failure path
# deterministically, without a RHEL container to run inside.

set -uo pipefail

REPO_ROOT="${1:?usage: verify-install-doc.sh REPO_ROOT}"
DOC="$REPO_ROOT/docs/09-installing-on-rhel.md"
NO_MODE_EXIT_CODE=3

FAILURES=0
fail() { echo "verify-install-doc.sh: FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
ok() { echo "verify-install-doc.sh: ok: $*"; }
note() { echo "verify-install-doc.sh: $*"; }

if [[ ! -f "$DOC" ]]; then
    echo "verify-install-doc.sh: $DOC does not exist" >&2
    exit 1
fi

# doc_row_cell PATTERN COLUMN [SCOPE_START [SCOPE_END]]: COLUMN (1-based,
# counting only the cells between the leading and trailing pipe) of the
# first Markdown table row matching PATTERN (an ERE), trimmed of
# surrounding whitespace. Prints nothing if no row matches.
#
# $DOC carries two tables whose rows both start "| RHEL N |" (the
# net-snmp table and the stock-python3/pip table just below it), so an
# unscoped PATTERN would silently match whichever table happens to come
# first -- this document's own version of the row-1-of-a-non-unique-match
# bug tests/test_mibs.sh already guards against elsewhere. SCOPE_START and
# SCOPE_END, when given, restrict the search to the lines between the
# first match of each (both matched literally, not as a regex, so a
# heading containing backticks or other ERE metacharacters is scoped
# correctly); SCOPE_END defaults to end of file.
doc_row_cell() {
    local pattern="$1" column="$2" scope_start="${3:-}" scope_end="${4:-}" line
    if [[ -n "$scope_start" ]]; then
        line="$(awk -v start="$scope_start" -v end="$scope_end" '
            index($0, start) { in_scope = 1 }
            in_scope && end != "" && index($0, end) { exit }
            in_scope { print }
        ' "$DOC" | grep -E "$pattern" | head -1)"
    else
        line="$(grep -E "$pattern" "$DOC" | head -1)"
    fi
    [[ -z "$line" ]] && return 0
    printf '%s' "$line" | awk -F'|' -v c="$column" '{
        n = 0
        for (i = 1; i <= NF; i++) {
            cell = $i
            gsub(/^[ \t]+|[ \t]+$/, "", cell)
            if (cell == "" && (i == 1 || i == NF)) continue
            n++
            if (n == c) { print cell; exit }
        }
    }'
}

# ---------------------------------------------------------------------------
# Which RHEL release this container actually is, from the OS itself, not
# from a build argument or an assumption baked into this script -- unless
# a caller overrides it (VERIFY_INSTALL_RHEL_MAJOR), which only
# tests/test_docs_install.sh does, to reach the extraction-failure path
# without a RHEL container.
# ---------------------------------------------------------------------------
RHEL_MAJOR="${VERIFY_INSTALL_RHEL_MAJOR:-}"
if [[ -z "$RHEL_MAJOR" && -f /etc/os-release ]]; then
    # shellcheck source=/dev/null
    RHEL_MAJOR="$(. /etc/os-release && printf '%s' "${VERSION_ID%%.*}")"
fi
if [[ -z "$RHEL_MAJOR" ]]; then
    echo "verify-install-doc.sh: ran in mode: none -- could not determine a RHEL major version from /etc/os-release (absent, or no VERSION_ID); nothing to verify" >&2
    exit "$NO_MODE_EXIT_CODE"
fi
echo "verify-install-doc.sh: ran in mode: RHEL $RHEL_MAJOR"
ok "running on RHEL $RHEL_MAJOR (from /etc/os-release)"
ROW_PATTERN="^\\| *RHEL ${RHEL_MAJOR} *\\|"

# ---------------------------------------------------------------------------
# 1. net-snmp version per release (docs/09's own table, lines ~33-37).
#    Scoped to this table's own heading, through the next one -- see
#    doc_row_cell's own comment for why an unscoped lookup here is wrong.
# ---------------------------------------------------------------------------
doc_netsnmp="$(doc_row_cell "$ROW_PATTERN" 2 "## The net-snmp command-line tools" "## Python")"
if ! command -v snmpget >/dev/null 2>&1; then
    fail "snmpget is not on PATH; cannot verify docs/09's net-snmp version claim for RHEL $RHEL_MAJOR"
elif [[ -z "$doc_netsnmp" ]]; then
    fail "docs/09 has no net-snmp version table row for RHEL $RHEL_MAJOR to check"
else
    live_netsnmp="$(snmpget -V 2>&1 | sed -n 's/^NET-SNMP version: //p')"
    if [[ "$doc_netsnmp" == "$live_netsnmp" ]]; then
        ok "net-snmp version for RHEL $RHEL_MAJOR: docs/09 says '$doc_netsnmp', matches this host"
    else
        fail "docs/09 says net-snmp on RHEL $RHEL_MAJOR is '$doc_netsnmp'; this host reports '$live_netsnmp'"
    fi
fi

# ---------------------------------------------------------------------------
# 2. Stock python3 / pip per release (docs/09's own table, lines ~57-61).
#    Read from the facts ci-entrypoint.sh captured before it installed
#    anything, not re-probed here: by the time this script runs,
#    ci-entrypoint.sh has already installed python3.12, which on at least
#    one image (ubi8) leaves /usr/bin/python3 itself resolving to that
#    just-installed interpreter rather than the image's own stock one, so
#    a live probe at this point would compare the document against a
#    filesystem this pipeline already changed. Falls back to a live probe,
#    noting the caveat, only when no caller supplied that snapshot (a
#    direct run of this script outside ci-entrypoint.sh, for instance).
# ---------------------------------------------------------------------------
STOCK_FACTS="$REPO_ROOT/.stock-python-facts.env"
if [[ -f "$STOCK_FACTS" ]]; then
    # shellcheck source=/dev/null
    . "$STOCK_FACTS"
else
    note "no $STOCK_FACTS snapshot found; probing /usr/bin/python3 live, which may already reflect a package this pipeline installed"
    if [[ -x /usr/bin/python3 ]]; then
        STOCK_PYTHON3_VERSION="$(/usr/bin/python3 --version 2>&1 | awk '{print $2}')"
    else
        STOCK_PYTHON3_VERSION="absent"
    fi
    if [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -m pip --version >/dev/null 2>&1; then
        STOCK_PIP_PRESENT="present"
    else
        STOCK_PIP_PRESENT="absent"
    fi
fi
# The net-snmp table above and this python/pip table both start their
# "RHEL N" rows identically -- see doc_row_cell's own comment -- so this
# lookup is scoped past this table's own heading too.
# shellcheck disable=SC2016  # single-quoted on purpose: a literal scope marker, not an expansion
doc_stock_python="$(doc_row_cell "$ROW_PATTERN" 2 'Stock `python3`')"
# shellcheck disable=SC2016
doc_stock_pip="$(doc_row_cell "$ROW_PATTERN" 3 'Stock `python3`')"

if [[ -z "$doc_stock_python" ]]; then
    fail "docs/09 has no stock-python3/pip table row for RHEL $RHEL_MAJOR to check"
else
    if [[ "$doc_stock_python" == "$STOCK_PYTHON3_VERSION" ]]; then
        ok "stock python3 for RHEL $RHEL_MAJOR: docs/09 says '$doc_stock_python', matches this host"
    else
        fail "docs/09 says stock python3 on RHEL $RHEL_MAJOR is '$doc_stock_python'; this host's /usr/bin/python3 reports '$STOCK_PYTHON3_VERSION'"
    fi

    if [[ "$doc_stock_pip" == "$STOCK_PIP_PRESENT" ]]; then
        ok "stock pip for RHEL $RHEL_MAJOR: docs/09 says '$doc_stock_pip', matches this host"
    else
        fail "docs/09 says stock pip on RHEL $RHEL_MAJOR is '$doc_stock_pip'; this host's /usr/bin/python3 -m pip is '$STOCK_PIP_PRESENT'"
    fi
fi

# ---------------------------------------------------------------------------
# 3. The -a/-x SNMPv3 algorithm lists (docs/09, lines ~39-41), which the
#    document claims are identical across all three releases.
# ---------------------------------------------------------------------------
if command -v snmpget >/dev/null 2>&1; then
    # shellcheck disable=SC2016,SC1003  # single-quoted on purpose: literal grep/tr patterns, not expansions
    doc_auth_algos="$(grep -oE '`MD5[^`]*`' "$DOC" | head -1 | tr -d '`' | tr -d '\\')"
    # shellcheck disable=SC2016,SC1003
    doc_priv_algos="$(grep -oE '`DES[^`]*`' "$DOC" | head -1 | tr -d '`' | tr -d '\\')"
    live_help="$(snmpget --help 2>&1)"
    live_auth_algos="$(printf '%s\n' "$live_help" | sed -nE 's/^ *-a PROTOCOL[[:space:]]+set authentication protocol \(([^)]*)\).*/\1/p')"
    live_priv_algos="$(printf '%s\n' "$live_help" | sed -nE 's/^ *-x PROTOCOL[[:space:]]+set privacy protocol \(([^)]*)\).*/\1/p')"
    if [[ -z "$doc_auth_algos" || -z "$live_auth_algos" ]]; then
        fail "could not extract the -a algorithm list from docs/09 or from 'snmpget --help' to compare"
    elif [[ "$doc_auth_algos" == "$live_auth_algos" ]]; then
        ok "-a algorithm list: docs/09 says '$doc_auth_algos', matches this host"
    else
        fail "docs/09's -a algorithm list is '$doc_auth_algos'; this host's snmpget --help says '$live_auth_algos'"
    fi
    if [[ -z "$doc_priv_algos" || -z "$live_priv_algos" ]]; then
        fail "could not extract the -x algorithm list from docs/09 or from 'snmpget --help' to compare"
    elif [[ "$doc_priv_algos" == "$live_priv_algos" ]]; then
        ok "-x algorithm list: docs/09 says '$doc_priv_algos', matches this host"
    else
        fail "docs/09's -x algorithm list is '$doc_priv_algos'; this host's snmpget --help says '$live_priv_algos'"
    fi
else
    fail "snmpget is not on PATH; cannot verify docs/09's -a/-x algorithm claims"
fi

# ---------------------------------------------------------------------------
# 4. Pinned package versions (docs/09, line ~85), against the venv
#    requirements.txt actually installs. Only checked once that venv
#    exists (as-ci.sh builds it before calling this script); silently
#    skipped, not failed, when it doesn't, since a caller that runs this
#    script before the venv step genuinely cannot check this one.
# ---------------------------------------------------------------------------
VENV_PIP="$REPO_ROOT/.venv/bin/pip"
if [[ -x "$VENV_PIP" ]]; then
    # shellcheck disable=SC2016  # single-quoted on purpose: a literal grep pattern, not an expansion
    for pkg_version in $(grep -oE '`(pysnmp|pysmi|pyasn1)==[0-9][^`]*`' "$DOC" | tr -d '`'); do
        pkg="${pkg_version%%==*}"
        doc_version="${pkg_version#*==}"
        live_version="$("$VENV_PIP" show "$pkg" 2>/dev/null | sed -n 's/^Version: //p')"
        if [[ -z "$live_version" ]]; then
            fail "docs/09 pins $pkg==$doc_version, but $pkg is not installed in $REPO_ROOT/.venv to check against"
        elif [[ "$doc_version" == "$live_version" ]]; then
            ok "pinned package $pkg: docs/09 says $doc_version, matches the installed venv"
        else
            fail "docs/09 pins $pkg==$doc_version; the installed venv has $pkg==$live_version"
        fi
    done
else
    note "unverified: $REPO_ROOT/.venv does not exist yet, so docs/09's pinned pysnmp/pysmi/pyasn1 versions were not checked against an installed venv this run"
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "verify-install-doc.sh: $FAILURES claim(s) in docs/09-installing-on-rhel.md diverged from this host." >&2
    exit 1
fi
echo "verify-install-doc.sh: all checkable docs/09-installing-on-rhel.md claims for RHEL $RHEL_MAJOR matched this host."
exit 0
