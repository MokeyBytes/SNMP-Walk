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
lint:
	@sh_files="$$(git ls-files '*.sh')"; \
	if [ -n "$$sh_files" ]; then \
		echo "shellcheck: $$sh_files" | tr ' ' '\n' | tail -n +2; \
		echo "$$sh_files" | xargs shellcheck --shell=bash; \
	fi
	@py_files="$$(git ls-files '*.py')"; \
	if [ -n "$$py_files" ]; then \
		ruff check $$py_files; \
	fi

# The full gate: the two structural checkers, lint, then every test
# suite. This is what .github/workflows/ci.yml runs, and what to run
# locally before opening a change (CONTRIBUTING.md).
check:
	python3 tests/check_oid_citations.py .
	python3 tests/check_links.py .
	$(MAKE) lint
	$(MAKE) test
