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
   `ruff` has a prebuilt `pip` wheel; install the same pinned version
   `.github/workflows/as-ci.sh` installs (`pip install ruff==0.16.5`), rather than
   whatever `pip` resolves as latest that day. A later ruff release can add or
   tighten a rule and fail a file this one passes, which is what pinning here
   protects against.
   `shellcheck` ships a static binary release at
   <https://github.com/koalaman/shellcheck/releases/tag/v0.11.0>, the same pinned
   version `.github/workflows/ci-entrypoint.sh` installs, or install it via your
   platform's own package manager (`brew install shellcheck` on macOS,
   `apt install shellcheck` on Debian/Ubuntu).

## Running the checks

```
make check
```

runs, in order: the OID citation checker, the relative-link checker, the reference-table
structural checker (`tests/check_reference_tables.py`: both `reference/oids.csv` and
`reference/enums.csv` parse with a real CSV reader, every row's field count matches the
header, and `confidence`, `table_root`, `numeric_oid`, and `source_url` hold values in
the shape those columns actually take), `lint` (shellcheck across every tracked `.sh`
file, ruff across every tracked `.py` file), then `test` (every suite in `tests/`).
`.github/workflows/ci.yml` runs the same sequence inside RHEL 9 and RHEL 10 containers;
there is one gate, not a local one and a separate CI one that can drift apart.

`make lab-up` / `make lab-down` start and stop the offline lab directly
(`docs/08-the-offline-lab.md`), if you want to poke at it by hand between test runs
rather than through `make test`.

## `pysnmp` on a developer machine (decision 77)

`pysnmp` is optional, and all three suites that read `pysnmp`-backed code paths
(`tests/test_lib_python.py`, `tests/test_inventory_audit.sh`, and
`tests/test_use_cases_interfaces.sh`) agree on what to do when it isn't installed: skip
the cases that need it, name every one they skipped, and still exit zero. A red run
therefore always means something is broken, never merely uninstalled.

- **Install it** (`.venv/bin/pip install -r requirements.txt`, which already pins
  `pysnmp`, `pysmi`, and `pyasn1`) to get full coverage on your own machine. This is the
  recommended default, since `make test` then behaves exactly like CI
  (`.github/workflows/ci.yml` always installs `requirements.txt`), and every suite runs
  every case.
- **Or don't.** `make test` still passes; each suite prints an `UNVERIFIED`/`SKIP` line
  naming the pysnmp-backed classes or comparisons it didn't run, so the gap stays visible
  in the output rather than missing quietly.

The lab being unreachable is a different situation, not covered by the above: most of
what these suites check depends on it, so a suite with no lab running still fails loudly
by default (`lab/lab.sh up` first, see "Running the checks" above). Set
`SNMPAUDIT_ALLOW_UNVERIFIED=1` if you deliberately want to run `tests/test_lib_python.py`
with no lab up, exercising only its pure-logic cases; the same `UNVERIFIED` message still
prints, so that gap stays visible too.

## When a citation looks stale: `tests/check_external_urls.py`

`tests/check_links.py` (part of `make check`) only checks this repository's own
relative links, on purpose (decision 85): a transient network failure must never redden
a merge. The external URLs a citation actually depends on (`reference/oids.csv`'s
`source_url` column, above all, plus the RFC/IANA/vendor links quoted in prose) get a
second, separate checker instead, and it is never called from `make check`, `make
lint`, or CI:

```
python3 tests/check_external_urls.py
```

It finds every distinct `http(s)://` URL in a tracked file, issues a `HEAD` request
(retrying as `GET` when a host rejects `HEAD`), and reports each one `REACHABLE`,
`MOVED`, `REFUSED` (the source answers but declines an automated request, as
cisco.com does; present and correct, not a citation to go replace), or `DEAD`, with the
file and line it was first found at. Run it by hand when a citation looks stale, or
periodically, rather than routinely, since it makes real network
calls and its result depends on the state of servers this repository does not control.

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
