# Contributing

## Before anything else: no fabricated OIDs

`reference/oids.csv` is the one place every OID in this repository is cited, and no
other file is allowed to introduce one that isn't attributable to it (see
`reference/`'s own material and the citation table's rows for what "attributable" means
here). `tests/check_oid_citations.py` enforces this and runs first in `make check`,
before anything else, for exactly that reason: a fabricated OID is a defect regardless
of whether the rest of a change is otherwise correct.

## Setup

1. Install `net-snmp-utils` and a Python 3.10+ interpreter. `docs/09-installing-on-rhel.md`
   covers this in full for RHEL and its rebuilds, including one gotcha specific to
   the offline lab's own virtual environment on RHEL 8 and 9.
2. `python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt` (this
   repository's own `.gitignore` already excludes `.venv/`, so a citation or link check
   run from a checkout with this venv in place never scans it).
3. `shellcheck` and `ruff` aren't `dnf`-installable on RHEL's default repositories.
   `ruff` has a prebuilt `pip` wheel (`.venv/bin/pip install ruff`, or install it
   alongside your own tooling); `shellcheck` ships a static binary release at
   <https://github.com/koalaman/shellcheck/releases/tag/v0.11.0>, the same pinned
   version `.github/workflows/ci-entrypoint.sh` installs, or install it via your
   platform's own package manager (`brew install shellcheck` on macOS,
   `apt install shellcheck` on Debian/Ubuntu).

## Running the checks

```
make check
```

runs, in order: the OID citation checker, the relative-link checker, `lint` (shellcheck
across every tracked `.sh` file, ruff across every tracked `.py` file), then `test`
(every suite in `tests/`). `.github/workflows/ci.yml` runs the same sequence inside RHEL
9 and RHEL 10 containers; there is one gate, not a local one and a separate CI one that
can drift apart.

`make lab-up` / `make lab-down` start and stop the offline lab directly
(`docs/08-the-offline-lab.md`), if you want to poke at it by hand between test runs
rather than through `make test`.

## `pysnmp` on a developer machine (decision 77)

Three suites read `pysnmp`-backed code paths, and they don't currently agree on what to
do when it isn't installed: `tests/test_lib_python.py` and `tests/test_inventory_audit.sh`
both exit non-zero and name what they skipped, while `tests/test_use_cases_interfaces.sh`
skips that one comparison and still exits zero. `.github/workflows/ci.yml` always
installs `requirements.txt`, so the inconsistency never surfaces there. On a developer
machine, it will, unless you do the same:

- **Install it** (`.venv/bin/pip install -r requirements.txt`, which already pins
  `pysnmp`, `pysmi`, and `pyasn1`). This is the recommended default: `make test` then
  behaves exactly like CI, every suite runs every case, and the question above never
  comes up.
- **Or run without it deliberately.** Set `SNMPAUDIT_ALLOW_UNVERIFIED=1` before `make
  test` (or before invoking a suite directly) and the two suites that would otherwise
  fail outright report what they skipped and exit on the cases that did run instead,
  matching the third suite's own behaviour. Don't set it by accident and read a genuine
  failure as an install gap; it changes what "green" means for those two suites, not
  what they check when they do run.

## Tests are standard-library `unittest`, not `pytest`

This repository's test suite runs on a stock enterprise host with nothing installed
(decision 26), so every Python test file uses `unittest` from the standard library.
Run one directly with `python3 -m unittest tests.test_whatever -v`, the same way
`tests/run_all.sh` does.

## Decisions and the glossary

`reference/mib-support-notes.md` and this repository's own numbered lessons are the
place for anything a contributor needs to know about the material. If you're working
from the effort's own process history (decision log, spec, scout returns), remember
that it's gitignored on purpose (this is a public teaching repository; process
artifacts aren't part of what it teaches) and won't be visible to anyone who has only
cloned it.
