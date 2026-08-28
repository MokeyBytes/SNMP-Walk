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

if ! command -v shellcheck >/dev/null 2>&1 || ! command -v ruff >/dev/null 2>&1; then
    echo "SKIP: test_lint.sh needs both shellcheck and ruff on PATH to prove" >&2
    echo "  make lint actually catches a genuine finding (CONTRIBUTING.md" >&2
    echo "  explains how to get both; this repository installs nothing for" >&2
    echo "  you -- decision 50)." >&2
    echo "test_lint.sh: 0 passed, 0 failed (skipped: shellcheck and/or ruff not on PATH)"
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

if [[ -d "$NO_GIT_DIR/.git" ]]; then
    fail "test setup error: $NO_GIT_DIR unexpectedly has a .git directory"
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
# 3. Inside this real repository, make lint must still pass: the fix must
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
