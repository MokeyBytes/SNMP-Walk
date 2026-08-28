#!/usr/bin/env bash
# Exercises `make lint`'s own file-listing logic, at the seam of its exit
# status (decision 84).
#
# `make lint` builds its shellcheck/ruff file lists from `git ls-files`.
# Assigning that straight into a shell variable swallows git's own exit
# status: any git failure -- no repository, a dubious-ownership refusal, a
# .git-less source export -- reads as an empty list, and an empty list
# read as "nothing to lint" is a silent, green no-op. This suite proves
# the fix from two directions: outside a git work tree, over files that
# genuinely fail lint, `make lint` must still fail; and inside a real
# repository (this one), it must still pass, so the fix does not turn a
# clean tree red.
#
# No lab dependency, so this runs alongside the other lab-free suites.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

summary() {
    echo
    echo "test_lint.sh: $PASS passed, $FAIL failed"
    [[ "$FAIL" -eq 0 ]]
}

MISSING_TOOLS=""
command -v shellcheck >/dev/null 2>&1 || MISSING_TOOLS="$MISSING_TOOLS shellcheck"
command -v ruff >/dev/null 2>&1 || MISSING_TOOLS="$MISSING_TOOLS ruff"
if [[ -n "$MISSING_TOOLS" ]]; then
    echo "SKIP: test_lint.sh needs$MISSING_TOOLS on PATH to prove make lint" >&2
    echo "  actually catches a genuine finding (CONTRIBUTING.md explains how" >&2
    echo "  to get both; this repository installs nothing for you -- decision 50)." >&2
    # Deliberately not "0 passed, 0 failed": that reads exactly like a
    # clean run of a suite that examined something, which is the shape
    # decision 96/97 both call a failed check wearing a passing check's
    # clothes. This suite ran zero of its checks, and says so.
    echo "test_lint.sh: SKIPPED --$MISSING_TOOLS not on PATH; 0 checks run"
    exit 0
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_lint.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

# ---------------------------------------------------------------------------
# 1. Outside a git work tree, with files that genuinely fail lint: the
#    documented reproduction of the defect this fix closes. Must fail.
# ---------------------------------------------------------------------------
NO_GIT_DIR="$WORK_DIR/no-git"
mkdir -p "$NO_GIT_DIR"
cp "$REPO_ROOT/Makefile" "$NO_GIT_DIR/Makefile"
cat > "$NO_GIT_DIR/bad.sh" <<'EOF'
#!/bin/bash
echo $UNDEFINED_VAR
EOF
cat > "$NO_GIT_DIR/bad.py" <<'EOF'
import os
x=1
EOF

# git -C ... rev-parse --is-inside-work-tree, not [[ -d "$NO_GIT_DIR/.git" ]]:
# the latter only ever sees a .git directly inside $NO_GIT_DIR, so it
# cannot detect the case that actually matters here -- $TMPDIR itself
# sitting inside an ancestor repository -- which is exactly the ownership
# question this test's own scenario depends on getting right.
if [[ "$(git -C "$NO_GIT_DIR" rev-parse --is-inside-work-tree 2>/dev/null)" == "true" ]]; then
    fail "test setup error: $NO_GIT_DIR unexpectedly sits inside a git work tree"
else
    LINT_OUT="$WORK_DIR/no-git-lint.out"
    if ( cd "$NO_GIT_DIR" && make lint ) >"$LINT_OUT" 2>&1; then
        fail "make lint exited 0 outside a git work tree, over files that genuinely fail lint: $(cat "$LINT_OUT")"
    else
        pass "make lint exits non-zero outside a git work tree, over files that genuinely fail lint"
    fi
    if grep -qi 'find' "$LINT_OUT"; then
        pass "make lint names the fallback scan mode (find) it used when git failed"
    else
        fail "make lint's output does not name which scan mode ran: $(cat "$LINT_OUT")"
    fi
    if grep -qi 'fatal:' "$LINT_OUT"; then
        pass "make lint prints git's own stderr (the actual reason ls-files failed), not just a guessed mode string"
    else
        fail "make lint's output does not include git's own stderr under the mode line: $(cat "$LINT_OUT")"
    fi
fi

# ---------------------------------------------------------------------------
# 2. Outside a git work tree, with clean files: must still pass, so the
#    fallback path itself is not the thing failing.
# ---------------------------------------------------------------------------
CLEAN_DIR="$WORK_DIR/no-git-clean"
mkdir -p "$CLEAN_DIR"
cp "$REPO_ROOT/Makefile" "$CLEAN_DIR/Makefile"
cat > "$CLEAN_DIR/good.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "hi"
EOF
chmod +x "$CLEAN_DIR/good.sh"
cat > "$CLEAN_DIR/good.py" <<'EOF'
x = 1
print(x)
EOF

if ( cd "$CLEAN_DIR" && make lint ) >"$WORK_DIR/clean-lint.out" 2>&1; then
    pass "make lint exits 0 outside a git work tree when the (fallback-found) files are actually clean"
else
    fail "make lint failed on clean files found via the find fallback: $(cat "$WORK_DIR/clean-lint.out")"
fi

# ---------------------------------------------------------------------------
# 3. Outside a git work tree, with a lint-failing file sitting inside a
#    directory the fallback must prune (decision 97): the gate must stay
#    green. Reproduces the real trigger measured against the main working
#    copy -- git ls-files gives dozens of files, the bare find fallback
#    gave hundreds, almost all of them inside lab/.venv -- without
#    depending on a real virtualenv actually being present.
# ---------------------------------------------------------------------------
IGNORED_DIR="$WORK_DIR/no-git-ignored"
mkdir -p "$IGNORED_DIR"
cp "$REPO_ROOT/Makefile" "$IGNORED_DIR/Makefile"
cat > "$IGNORED_DIR/good.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "hi"
EOF
chmod +x "$IGNORED_DIR/good.sh"
cat > "$IGNORED_DIR/good.py" <<'EOF'
x = 1
print(x)
EOF
mkdir -p "$IGNORED_DIR/lab/.venv/bin" "$IGNORED_DIR/.venv/lib" "$IGNORED_DIR/mibs/downloaded"
cat > "$IGNORED_DIR/lab/.venv/bin/vendored.py" <<'EOF'
import os
x=1
EOF
cat > "$IGNORED_DIR/.venv/lib/vendored.py" <<'EOF'
import os
y=1
EOF
cat > "$IGNORED_DIR/mibs/downloaded/vendored.py" <<'EOF'
import os
z=1
EOF

if ( cd "$IGNORED_DIR" && make lint ) >"$WORK_DIR/ignored-lint.out" 2>&1; then
    pass "make lint's find fallback prunes lab/.venv, .venv, and mibs/downloaded rather than linting the vendored files inside them"
else
    fail "make lint failed outside a git work tree with only ignorable directories containing lint-failing files: $(cat "$WORK_DIR/ignored-lint.out")"
fi
if grep -q 'vendored.py' "$WORK_DIR/ignored-lint.out"; then
    fail "make lint's find fallback scanned a file inside an ignorable directory: $(cat "$WORK_DIR/ignored-lint.out")"
else
    pass "make lint's find fallback never names a file inside an ignorable directory"
fi

# ---------------------------------------------------------------------------
# 4. Inside this real repository, make lint must still pass: the fix must
#    not turn a clean, git-scoped tree red.
# ---------------------------------------------------------------------------
if ( cd "$REPO_ROOT" && make lint ) >"$WORK_DIR/repo-lint.out" 2>&1; then
    pass "make lint still passes inside the real repository (git-scoped mode)"
else
    fail "make lint failed inside the real repository: $(cat "$WORK_DIR/repo-lint.out")"
fi
if grep -qi 'git ls-files' "$WORK_DIR/repo-lint.out"; then
    pass "make lint names git ls-files as its scan mode inside a real repository"
else
    fail "make lint's output inside a real repository does not name the git scan mode: $(cat "$WORK_DIR/repo-lint.out")"
fi

summary
exit $?
