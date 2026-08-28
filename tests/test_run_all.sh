#!/usr/bin/env bash
# Exercises tests/run_all.sh's own SIGINT handling: `make test` (this
# script) must stop on Ctrl-C, not silently continue to the next suite.
#
# Ten of twelve shell suites use `set -uo pipefail` without `-e`, so a
# command killed mid-suite does not on its own abort that suite; and
# without an explicit trap in run_all.sh itself, bash does not re-raise a
# pending SIGINT received while a suite's exit status is being tested as
# the condition of an `if` (run_shell_suite's own shape). This exercises
# the real script directly, under real job control, rather than a
# stand-in: a background job started under `set -m` gets its own process
# group even in a non-interactive script, so a group-wide SIGINT here
# reproduces what a terminal actually delivers on Ctrl-C -- the whole
# foreground process group, run_all.sh and whichever suite it is
# currently running alike -- rather than only the top-level script.
#
# No lab dependency of its own: it interrupts run_all.sh well before any
# suite it starts would tear one down cleanly, so this runs alongside the
# other lab-free suites rather than needing one of its own.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

summary() {
    echo
    echo "test_run_all.sh: $PASS passed, $FAIL failed"
    [[ "$FAIL" -eq 0 ]]
}

OUT="$(mktemp)"
trap 'rm -f "$OUT"' EXIT

set -m
"$REPO_ROOT/tests/run_all.sh" >"$OUT" 2>&1 &
RUN_PID=$!
set +m

sleep 2
kill -INT -- "-$RUN_PID" 2>/dev/null || kill -INT "$RUN_PID" 2>/dev/null || true

WAITED=0
while kill -0 "$RUN_PID" 2>/dev/null && [[ "$WAITED" -lt 30 ]]; do
    sleep 1
    WAITED=$((WAITED + 1))
done

if kill -0 "$RUN_PID" 2>/dev/null; then
    kill -KILL -- "-$RUN_PID" 2>/dev/null || kill -KILL "$RUN_PID" 2>/dev/null || true
    wait "$RUN_PID" 2>/dev/null
    fail "tests/run_all.sh did not exit within 30s of receiving SIGINT: $(cat "$OUT")"
else
    wait "$RUN_PID"
    STATUS=$?
    if [[ "$STATUS" -eq 130 ]]; then
        pass "tests/run_all.sh exits 130 on SIGINT rather than continuing to the next suite"
    else
        fail "tests/run_all.sh exited $STATUS on SIGINT, not 130: $(cat "$OUT")"
    fi
    if grep -q '# summary' "$OUT"; then
        fail "tests/run_all.sh printed its end-of-run summary despite being interrupted: $(cat "$OUT")"
    else
        pass "tests/run_all.sh did not run to completion after being interrupted"
    fi
fi

summary
exit $?
