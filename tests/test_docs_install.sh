#!/usr/bin/env bash
# Exercises .github/workflows/verify-install-doc.sh: docs/09's install
# facts are checked against a live host, not trusted as unchecked
# transcription (P2, this slice's review round).
#
# Before this file existed, verify-install-doc.sh was called only from
# .github/workflows/as-ci.sh, was not a suite, was not in
# tests/run_all.sh, and `make check` never reached it: a contributor who
# edited docs/09's tables and ran the repository's own gate got a green
# run, and the divergence only surfaced after a push. This suite calls
# the one implementation directly -- .github/workflows/verify-install-doc.sh
# itself, never a copy of its logic -- the same way as-ci.sh does, so CI
# and a local `make check` run the identical check.
#
# Registration is outstanding: tests/run_all.sh is owned by a slice
# building in parallel and this suite could not add itself there. It
# needs one line alongside the other no-lab suites, for example:
#   run_shell_suite "test_docs_install.sh" "$SCRIPT_DIR/test_docs_install.sh"
#
# This host is not RHEL, so the live run below is expected to report "no
# mode to verify" (verify-install-doc.sh's own NO_MODE_EXIT_CODE) rather
# than a genuine pass or fail; that is treated as a skip, counted and
# stated on stdout, never folded into a silent pass (CONTEXT.md: a check
# that examines nothing has failed, not passed -- decision 77 already
# gives this repository's suites that shape for an absent dependency, and
# this is the same shape for an absent OS). Two further checks exercise
# the RHEL-shaped behaviour directly, using VERIFY_INSTALL_RHEL_MAJOR to
# force a mode this host does not actually have, so neither depends on
# this host or CI's RHEL/UBI images to run.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERIFY_SCRIPT="$REPO_ROOT/.github/workflows/verify-install-doc.sh"
DOC="$REPO_ROOT/docs/09-installing-on-rhel.md"
NO_MODE_EXIT_CODE=3

FAILURES=0
SKIPS=0
SKIP_NAMES=""

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

skip() {
    echo "SKIP: $*"
    SKIPS=$((SKIPS + 1))
    if [[ -z "$SKIP_NAMES" ]]; then
        SKIP_NAMES="$*"
    else
        SKIP_NAMES="$SKIP_NAMES; $*"
    fi
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_docs_install.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

if [[ ! -x "$VERIFY_SCRIPT" ]]; then
    fail "$VERIFY_SCRIPT does not exist or is not executable"
    echo "test_docs_install.sh: $FAILURES check(s) failed" >&2
    exit 1
fi

echo "=== verify-install-doc.sh, run against this host exactly as as-ci.sh runs it ==="
LIVE_OUT="$WORK_DIR/live.out"
bash "$VERIFY_SCRIPT" "$REPO_ROOT" >"$LIVE_OUT" 2>&1
live_status=$?
if [[ "$live_status" -eq 0 ]]; then
    pass "verify-install-doc.sh passed outright against this host: $(tail -1 "$LIVE_OUT")"
elif [[ "$live_status" -eq "$NO_MODE_EXIT_CODE" ]]; then
    skip "verify-install-doc.sh: this host is not RHEL-shaped (no /etc/os-release VERSION_ID), so docs/09's install facts were not checked here; .github/workflows/ci.yml checks them inside RHEL/UBI images"
else
    fail "verify-install-doc.sh failed against this host (exit $live_status): $(cat "$LIVE_OUT")"
fi

echo "=== verify-install-doc.sh fails loudly, not silently, when docs/09's own table has no row to check (S3) ==="
# A docs/09 with its RHEL 9 net-snmp row deleted, forced into RHEL 9 mode
# with VERIFY_INSTALL_RHEL_MAJOR: the script has a mode to run in, but
# nothing in the document to check that mode's net-snmp claim against.
# Before S3, the sibling defect (no mode at all) exited 0; this proves
# the doc-side version of "examined nothing" was never silent to begin
# with, and stays that way.
BROKEN_REPO="$WORK_DIR/broken-repo"
mkdir -p "$BROKEN_REPO/docs"
sed '/| RHEL 9 | 5\.9\.1 |/d' "$DOC" >"$BROKEN_REPO/docs/09-installing-on-rhel.md"
BROKEN_OUT="$WORK_DIR/broken.out"
VERIFY_INSTALL_RHEL_MAJOR=9 bash "$VERIFY_SCRIPT" "$BROKEN_REPO" >"$BROKEN_OUT" 2>&1
broken_status=$?
if [[ "$broken_status" -eq 0 ]]; then
    fail "verify-install-doc.sh exited 0 against a docs/09 with its RHEL 9 net-snmp row deleted -- it examined nothing for that claim and should have failed"
elif [[ "$broken_status" -eq "$NO_MODE_EXIT_CODE" ]]; then
    fail "verify-install-doc.sh reported 'no mode' against a forced RHEL_MAJOR=9, rather than failing on the missing table row"
elif grep -q "has no net-snmp version table row for RHEL 9" "$BROKEN_OUT"; then
    pass "verify-install-doc.sh fails loudly (exit $broken_status) and names the missing row, when docs/09's own extraction pattern matches nothing"
else
    fail "verify-install-doc.sh failed against the broken docs/09 (exit $broken_status) but did not name the missing net-snmp row: $(cat "$BROKEN_OUT")"
fi

echo "=== verify-install-doc.sh's doc_row_cell is scoped to the table it's asked about, not whichever RHEL-N table comes first (S3, line 70) ==="
# Regression guard for the exact line-70 finding: docs/09 carries two
# tables whose rows both start "| RHEL N |" (net-snmp, then stock
# python3/pip below it), so the same PATTERN and COLUMN must return
# different, table-correct values depending on which table SCOPE_START
# names -- proving the scoping argument is actually load-bearing, not
# merely present. Extracted directly out of the real script and run
# against the real, unmodified docs/09, not a reimplementation of the
# lookup.
DOC_ROW_CELL_FILE="$WORK_DIR/doc_row_cell.sh"
awk '/^doc_row_cell\(\) \{/,/^}/' "$VERIFY_SCRIPT" >"$DOC_ROW_CELL_FILE"
if [[ -s "$DOC_ROW_CELL_FILE" ]]; then
    scoped_result="$(
        # shellcheck disable=SC1090
        source "$DOC_ROW_CELL_FILE"
        doc_row_cell '^\| *RHEL 9 *\|' 2 "## The net-snmp command-line tools" "## Python"
    )"
    if [[ "$scoped_result" == "5.9.1" ]]; then
        pass "doc_row_cell scoped to the net-snmp table's RHEL 9 row returns '5.9.1'"
    else
        fail "doc_row_cell scoped to the net-snmp table's RHEL 9 row returned '$scoped_result', expected '5.9.1'"
    fi

    other_table_result="$(
        # shellcheck disable=SC1090
        source "$DOC_ROW_CELL_FILE"
        # shellcheck disable=SC2016  # single-quoted on purpose: a literal scope marker, not an expansion
        doc_row_cell '^\| *RHEL 9 *\|' 2 'Stock `python3`'
    )"
    if [[ "$other_table_result" == "3.9.25" ]]; then
        pass "the identical PATTERN and COLUMN, scoped to the stock-python3/pip table instead, returns '3.9.25' -- the scope argument, not accidental table order, decides which table answers"
    else
        fail "doc_row_cell scoped to the stock-python3/pip table's RHEL 9 row (column 2) returned '$other_table_result', expected '3.9.25'"
    fi
else
    fail "could not extract doc_row_cell out of $VERIFY_SCRIPT to test it"
fi

echo
if [[ "$FAILURES" -eq 0 ]]; then
    if [[ "$SKIPS" -gt 0 ]]; then
        echo "test_docs_install.sh: all checks passed ($SKIPS skipped: $SKIP_NAMES)"
    else
        echo "All checks passed."
    fi
    exit 0
else
    echo "$FAILURES check(s) failed."
    exit 1
fi
