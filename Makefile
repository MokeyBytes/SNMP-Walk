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
# fallback when it fails, mirroring tests/check_links.py and
# tests/check_oid_citations.py; either way, an empty file list fails the
# build rather than passing it, because a check that examined nothing has
# failed, not passed.
lint:
	@sh_mode="git ls-files"; \
	if sh_files="$$(git ls-files '*.sh' 2>/dev/null)"; then \
		:; \
	else \
		sh_mode="find (git failed: not a repository, or another git error)"; \
		sh_files="$$(find . -path './.git' -prune -o -type f -name '*.sh' -print)"; \
	fi; \
	echo "lint: shellcheck file list from: $$sh_mode"; \
	if [ -z "$$sh_files" ]; then \
		echo "lint: FAILED -- no .sh files found ($$sh_mode); an empty file list must never pass as a clean run" >&2; \
		exit 1; \
	fi; \
	echo "$$sh_files" | tr ' ' '\n'; \
	echo "$$sh_files" | xargs shellcheck --shell=bash
	@py_mode="git ls-files"; \
	if py_files="$$(git ls-files '*.py' 2>/dev/null)"; then \
		:; \
	else \
		py_mode="find (git failed: not a repository, or another git error)"; \
		py_files="$$(find . -path './.git' -prune -o -type f -name '*.py' -print)"; \
	fi; \
	echo "lint: ruff file list from: $$py_mode"; \
	if [ -z "$$py_files" ]; then \
		echo "lint: FAILED -- no .py files found ($$py_mode); an empty file list must never pass as a clean run" >&2; \
		exit 1; \
	fi; \
	ruff check $$py_files

# The full gate: the two structural checkers, lint, then every test
# suite. This is what .github/workflows/ci.yml runs, and what to run
# locally before opening a change (CONTRIBUTING.md).
check:
	python3 tests/check_oid_citations.py .
	python3 tests/check_links.py .
	$(MAKE) lint
	$(MAKE) test
