#!/usr/bin/env bash
# Runs every test suite in this repository and reports one pass/fail
# summary line per suite, exiting non-zero if any of them failed.
#
# Each suite gets its own simulator instance on its own port (decision
# 75): most suites already start and stop their own lab copy, and this
# script never runs two of them at once, so their default ports never
# collide even where a suite's own port isn't overridable
# (tests/test_lab.sh and tests/test_mibs.sh both pin 11161). Two suites
# don't manage a lab themselves and instead expect one already running
# against LAB_HOST/LAB_PORT (tests/test_use_cases_interfaces.sh,
# tests/test_lib_python.py); this script brings one up on its own port
# before each and tears it down after, rather than assuming a lab some
# earlier suite already stopped is still there — this is the exact
# failure decision 75 records.
#
# Usage: tests/run_all.sh
#
# SNMPAUDIT_ALLOW_UNVERIFIED, if set to 1, is passed through unchanged to
# whichever suite reads it -- currently only tests/test_lib_python.py,
# and only for its own unreachable-lab case, not the separate
# missing-pysnmp one. See CONTRIBUTING.md for what it changes.

set -uo pipefail

# Ten of twelve shell suites use `set -uo pipefail` without `-e`, so a
# command killed mid-suite does not on its own abort that suite: it just
# continues past whatever the killed command would have asserted, and
# can still exit 0. Separately, bash does not reliably re-raise a
# pending interrupt received while a foreground command's exit status is
# being tested as the condition of an `if` -- exactly
# run_shell_suite/run_python_suite's own shape below -- unless an
# explicit trap is registered for it; the default disposition is not
# enough. Without this trap, Ctrl-C during `make test` could leave the
# run silently continuing to the next suite instead of stopping.
trap 'exit 130' INT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LAB_SH="$REPO_ROOT/lab/lab.sh"

# The python3 -m unittest tests.<module> invocations below name their
# module as a package path relative to REPO_ROOT, so this script must
# actually be running from there: invoked from anywhere else (a
# contributor's own cwd, for example), the import fails before a single
# test runs.
cd "$REPO_ROOT" || exit 1

FAILED_SUITES=()
PASSED_SUITES=()

run_shell_suite() {
    local name="$1"
    local path="$2"
    local status
    echo ""
    echo "############################################################"
    echo "# $name"
    echo "############################################################"
    "$path"
    status=$?
    if [[ "$status" -eq 0 ]]; then
        PASSED_SUITES+=("$name")
    elif [[ "$status" -ge 128 ]]; then
        # Killed by a signal (128 + signal number), not an ordinary
        # non-zero exit: recorded as failed explicitly, in case this
        # suite's own top-level process is what the signal reached
        # directly (a suite lacking -e that survives an interrupted
        # inner command is a different, narrower gap this script alone
        # cannot close -- see decisions.md, review round 1, finding A6).
        echo "FAIL: $name was interrupted (signal $((status - 128)))" >&2
        FAILED_SUITES+=("$name (interrupted)")
    else
        FAILED_SUITES+=("$name")
    fi
}

run_python_suite() {
    local name="$1"
    local module="$2"
    local status
    echo ""
    echo "############################################################"
    echo "# $name"
    echo "############################################################"
    python3 -m unittest "$module" -v
    status=$?
    if [[ "$status" -eq 0 ]]; then
        PASSED_SUITES+=("$name")
    elif [[ "$status" -ge 128 ]]; then
        echo "FAIL: $name was interrupted (signal $((status - 128)))" >&2
        FAILED_SUITES+=("$name (interrupted)")
    else
        FAILED_SUITES+=("$name")
    fi
}

# Suites that manage their own lab instance's whole lifecycle (up and
# down), on the port shown. Run one at a time, so a fixed port
# (test_lab.sh, test_mibs.sh) never collides with the previous suite's
# already-torn-down instance.
LAB_PORT=11161 run_shell_suite "test_lab.sh"             "$SCRIPT_DIR/test_lab.sh"
LAB_PORT=11161 run_shell_suite "test_mibs.sh"             "$SCRIPT_DIR/test_mibs.sh"
LAB_PORT=11162 run_shell_suite "test_lib_bash.sh"         "$SCRIPT_DIR/test_lib_bash.sh"
LAB_PORT=11163 run_shell_suite "test_port_audit.sh"       "$SCRIPT_DIR/test_port_audit.sh"
LAB_PORT=11164 run_shell_suite "test_inventory_audit.sh"  "$SCRIPT_DIR/test_inventory_audit.sh"
LAB_PORT=11165 run_shell_suite "test_use_cases_system.sh" "$SCRIPT_DIR/test_use_cases_system.sh"

# Suites with no lab dependency at all.
run_shell_suite "test_docs_core.sh"   "$SCRIPT_DIR/test_docs_core.sh"
run_shell_suite "test_docs_switch.sh" "$SCRIPT_DIR/test_docs_switch.sh"
run_shell_suite "test_docs_install.sh" "$SCRIPT_DIR/test_docs_install.sh"
run_shell_suite "test_lint.sh"        "$SCRIPT_DIR/test_lint.sh"
# Runs a whole second, nested copy of this script and interrupts it
# (decision-log finding A6); placed after every suite above that manages
# its own lab so the nested copy's own test_lab.sh/test_mibs.sh do not
# collide with a lab this run started and has not torn down yet.
run_shell_suite "test_run_all.sh"     "$SCRIPT_DIR/test_run_all.sh"
run_python_suite "test_check_oid_citations.py" "tests.test_check_oid_citations"
run_python_suite "test_check_links.py"         "tests.test_check_links"
run_python_suite "test_check_reference_tables.py" "tests.test_check_reference_tables"
run_python_suite "test_checks_refuse_empty_input.py" "tests.test_checks_refuse_empty_input"
run_python_suite "test_scan_scope.py"          "tests.test_scan_scope"
# check_external_urls.py itself makes real network calls and is never
# wired into make check (decision 85); its own test suite is hermetic --
# every test injects a fake fetch rather than touching the network -- so
# it runs here like any other suite.
run_python_suite "test_check_external_urls.py" "tests.test_check_external_urls"

# Suites that expect a lab already running on LAB_HOST/LAB_PORT, rather
# than starting one themselves (decision 75's own example of the failure
# this script exists to avoid). Each gets a dedicated instance on its own
# port, brought up here and torn down after, rather than reusing whatever
# port an earlier self-managing suite happened to pick.
#
# Every suite that manages its own lab traps its teardown; this loop is
# the one place a lab is started by run_all.sh itself, so it needs its
# own trap too, or an interrupted `make test` (Ctrl-C mid-suite) leaves
# the snmpsim responder it just started running as an orphan.
DEDICATED_LAB_PORT=""
_teardown_dedicated_lab() {
    if [[ -n "$DEDICATED_LAB_PORT" ]]; then
        LAB_PORT="$DEDICATED_LAB_PORT" "$LAB_SH" down >/dev/null 2>&1 || true
        DEDICATED_LAB_PORT=""
    fi
}
trap _teardown_dedicated_lab EXIT

for entry in \
    "test_use_cases_interfaces.sh:shell:$SCRIPT_DIR/test_use_cases_interfaces.sh:11166" \
    "test_lib_python.py:python:tests.test_lib_python:11167"
do
    name="${entry%%:*}"; rest="${entry#*:}"
    kind="${rest%%:*}"; rest="${rest#*:}"
    target="${rest%%:*}"; port="${rest##*:}"

    echo ""
    echo "starting a dedicated lab instance on port $port for $name..."
    if ! LAB_PORT="$port" "$LAB_SH" up; then
        echo "FAIL: could not start the lab on port $port for $name" >&2
        FAILED_SUITES+=("$name")
        continue
    fi
    DEDICATED_LAB_PORT="$port"

    if [[ "$kind" == "shell" ]]; then
        LAB_HOST=127.0.0.1 LAB_PORT="$port" run_shell_suite "$name" "$target"
    else
        LAB_HOST=127.0.0.1 LAB_PORT="$port" run_python_suite "$name" "$target"
    fi

    _teardown_dedicated_lab
done

echo ""
echo "############################################################"
echo "# summary"
echo "############################################################"
echo "passed: ${#PASSED_SUITES[@]}"
for s in "${PASSED_SUITES[@]:-}"; do
    [[ -n "$s" ]] && echo "  ok   $s"
done
echo "failed: ${#FAILED_SUITES[@]}"
for s in "${FAILED_SUITES[@]:-}"; do
    [[ -n "$s" ]] && echo "  FAIL $s"
done

if [[ "${#FAILED_SUITES[@]}" -gt 0 ]]; then
    exit 1
fi
exit 0
