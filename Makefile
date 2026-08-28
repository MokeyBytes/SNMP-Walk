# Wires up commands that already exist elsewhere in this repository; see
# CONTRIBUTING.md for what each one actually runs and why, and
# .github/workflows/ci.yml, which runs these same targets rather than a
# separate copy of their commands.

.PHONY: lab-up lab-down test lint check

# Start/stop the offline lab (docs/08-the-offline-lab.md) on its default
# port, 127.0.0.1:11161. Override with LAB_PORT=... to run alongside
# another already-running copy.
lab-up:
	lab/lab.sh up

lab-down:
	lab/lab.sh down

# Every test suite in tests/, each against its own lab instance on its
# own port (decision 75); see tests/run_all.sh for the port assignment
# and why two suites get a lab started for them rather than starting
# their own.
test:
	tests/run_all.sh

# shellcheck on every tracked .sh file, ruff on every tracked .py file.
# Matches what individual suites already assert about the files they
# own; this is the same check across the whole repository at once.
#
# `files="$(git ls-files ...)"` alone swallows git's own exit status: any
# git failure (no repository, a dubious-ownership refusal, a .git-less
# source export) reads as an empty list, and an empty list read as
# "nothing to lint" is a silent, green no-op (decision 84). git's exit
# status is captured explicitly here instead, with a filesystem-walk
# fallback when it fails; either way, an empty file list fails the build
# rather than passing it, because a check that examined nothing has
# failed, not passed. git's own stderr is captured and printed under the
# mode line too, rather than discarded, so a dubious-ownership refusal
# still tells the reader what to do about it (it used to, before the
# git-failure path grew a mode string that guessed instead).
#
# The fallback prunes the same directories a real working copy grows
# that this repository's own .gitignore lists and a walk can reach
# (lab/.venv, .venv, mibs/downloaded, lab/run, plus .git and Python's
# cache directories) -- decision 97: the fallback fires exactly where a
# real working copy exists (the dubious-ownership case, and the
# published `docker run -v "$(pwd)":/repo` reproduction from a git
# worktree), and a real working copy has a virtualenv. Without this, the
# fallback that was added so the gate could not silently pass ended up a
# gate that could not pass at all in such a copy: hundreds of vendored
# files, none of them owned by this repository. find -print0 / xargs -0
# throughout, so a vendored path containing a space cannot break the
# command (tests/_scan_scope.py, this checker's Python counterpart,
# names the identical pruned list).
PRUNE_EXPR = \( -path './lab/.venv' -o -path './.venv' -o -path './mibs/downloaded' \
	-o -path './lab/run' -o -name '__pycache__' -o -name '.pytest_cache' \
	-o -name '.git' \) -prune

lint:
	@sh_mode="git ls-files"; \
	sh_err="$$(mktemp)"; sh_list="$$(mktemp)"; \
	trap 'rm -f "$$sh_err" "$$sh_list"' EXIT; \
	if git ls-files -z '*.sh' >"$$sh_list" 2>"$$sh_err"; then \
		:; \
	else \
		sh_mode="find (git failed: see stderr below)"; \
		find . $(PRUNE_EXPR) -o -type f -name '*.sh' -print0 >"$$sh_list"; \
	fi; \
	echo "lint: shellcheck file list from: $$sh_mode"; \
	if [ -s "$$sh_err" ]; then \
		echo "lint: git said:" >&2; \
		sed 's/^/  /' "$$sh_err" >&2; \
	fi; \
	if [ ! -s "$$sh_list" ]; then \
		echo "lint: FAILED -- no .sh files found ($$sh_mode); an empty file list must never pass as a clean run" >&2; \
		exit 1; \
	fi; \
	tr '\0' '\n' <"$$sh_list"; \
	xargs -0 shellcheck --shell=bash <"$$sh_list"
	@py_mode="git ls-files"; \
	py_err="$$(mktemp)"; py_list="$$(mktemp)"; \
	trap 'rm -f "$$py_err" "$$py_list"' EXIT; \
	if git ls-files -z '*.py' >"$$py_list" 2>"$$py_err"; then \
		:; \
	else \
		py_mode="find (git failed: see stderr below)"; \
		find . $(PRUNE_EXPR) -o -type f -name '*.py' -print0 >"$$py_list"; \
	fi; \
	echo "lint: ruff file list from: $$py_mode"; \
	if [ -s "$$py_err" ]; then \
		echo "lint: git said:" >&2; \
		sed 's/^/  /' "$$py_err" >&2; \
	fi; \
	if [ ! -s "$$py_list" ]; then \
		echo "lint: FAILED -- no .py files found ($$py_mode); an empty file list must never pass as a clean run" >&2; \
		exit 1; \
	fi; \
	xargs -0 ruff check <"$$py_list"

# The full gate: the three structural checkers, lint, then every test
# suite. This is what .github/workflows/ci.yml runs, and what to run
# locally before opening a change (CONTRIBUTING.md).
check:
	python3 tests/check_oid_citations.py .
	python3 tests/check_links.py .
	python3 tests/check_reference_tables.py .
	$(MAKE) lint
	$(MAKE) test
