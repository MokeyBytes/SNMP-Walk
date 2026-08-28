#!/usr/bin/env python3
"""Fail the build if any numeric OID in this repository lacks a citation.

Every numeric OID printed anywhere in the repository — in a script, a
document, a fixture, a CSV — must be either exactly equal to, or a
descendant of, some ``numeric_oid`` value in ``reference/oids.csv``. That
table is the single place every OID in this repository is verified and
cited; nothing downstream is permitted to introduce one that is not in it.

Usage:
    check_oid_citations.py [ROOT]

ROOT defaults to the repository root, taken as the parent directory of the
directory this script lives in (i.e. the directory containing both
``reference/`` and ``tests/``). Tests pass an explicit ROOT so they can
point the checker at a throwaway directory instead.

Standard library only, so this runs unmodified on a stock enterprise host.
"""

from __future__ import annotations

import csv
import fnmatch
import re
import sys
from pathlib import Path

# Dotted-decimal OID, rooted at 1.3.6.1 (the standard internet subtree) or
# at 1.0.8802 (LLDP-MIB's IEEE-assigned root), with at least six arcs total.
OID_PATTERN = re.compile(
    r"\b(?:1\.3\.6\.1|1\.0\.8802)(?:\.\d+){3,}\b"
)

SCAN_GLOBS = ("*.sh", "*.py", "*.md", "*.snmprec", "*.csv", "*.txt")

# Always excluded from scanning, regardless of the exceptions file.
ALWAYS_EXCLUDED_RELATIVE_PATHS = {
    "reference/oids.csv",
    "reference/oid-exceptions.txt",
}

INLINE_IGNORE_MARKER = "oid-check: ignore"

# Directories never descended into, independent of the exceptions file.
SKIP_DIR_NAMES = {".git"}


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def load_cited_oids(root: Path) -> list[tuple[int, ...]]:
    """Read reference/oids.csv and return every numeric_oid as a tuple of
    ints, so descendant matching is a tuple-prefix comparison."""
    oids_csv = root / "reference" / "oids.csv"
    if not oids_csv.is_file():
        print(f"error: {oids_csv} does not exist", file=sys.stderr)
        sys.exit(2)

    cited: list[tuple[int, ...]] = []
    with oids_csv.open(newline="") as fh:
        reader = csv.DictReader(fh)
        if reader.fieldnames is None or "numeric_oid" not in reader.fieldnames:
            print(
                f"error: {oids_csv} is missing the numeric_oid column",
                file=sys.stderr,
            )
            sys.exit(2)
        for row in reader:
            value = (row.get("numeric_oid") or "").strip()
            if not value:
                continue
            try:
                cited.append(tuple(int(part) for part in value.split(".")))
            except ValueError:
                print(
                    f"error: {oids_csv} has a non-numeric numeric_oid: {value!r}",
                    file=sys.stderr,
                )
                sys.exit(2)
    return cited


def load_exceptions(root: Path) -> list[str]:
    """Read reference/oid-exceptions.txt: one OID or glob per line,
    '#' comments allowed, blank lines ignored."""
    exceptions_path = root / "reference" / "oid-exceptions.txt"
    patterns: list[str] = []
    if not exceptions_path.is_file():
        return patterns
    for raw_line in exceptions_path.read_text().splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if line:
            patterns.append(line)
    return patterns


def is_cited(oid: str, cited: list[tuple[int, ...]]) -> bool:
    try:
        parts = tuple(int(part) for part in oid.split("."))
    except ValueError:
        return False
    for candidate in cited:
        if parts[: len(candidate)] == candidate:
            return True
    return False


def is_excepted(oid: str, exception_patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(oid, pattern) for pattern in exception_patterns)


def iter_scanned_files(root: Path):
    excluded = {root / rel for rel in ALWAYS_EXCLUDED_RELATIVE_PATHS}
    checker_path = Path(__file__).resolve()
    seen: set[Path] = set()
    for pattern in SCAN_GLOBS:
        for path in root.rglob(pattern):
            if not path.is_file():
                continue
            if any(part in SKIP_DIR_NAMES for part in path.parts):
                continue
            resolved = path.resolve()
            if resolved == checker_path:
                continue
            if path in excluded or resolved in {p.resolve() for p in excluded}:
                continue
            if resolved in seen:
                continue
            seen.add(resolved)
            yield path


def check(root: Path) -> int:
    cited = load_cited_oids(root)
    exception_patterns = load_exceptions(root)

    findings: list[tuple[Path, int, str]] = []
    checked_count = 0
    files_with_oids = 0

    for path in sorted(iter_scanned_files(root)):
        try:
            text = path.read_text(errors="replace")
        except (UnicodeDecodeError, OSError):
            continue

        file_had_oid = False
        for lineno, line in enumerate(text.splitlines(), start=1):
            if INLINE_IGNORE_MARKER in line:
                continue
            for match in OID_PATTERN.finditer(line):
                oid = match.group(0)
                checked_count += 1
                file_had_oid = True
                if is_cited(oid, cited):
                    continue
                if is_excepted(oid, exception_patterns):
                    continue
                findings.append((path, lineno, oid))
        if file_had_oid:
            files_with_oids += 1

    if findings:
        print(
            f"OID citation check FAILED: {len(findings)} uncited OID(s) found\n",
            file=sys.stderr,
        )
        for path, lineno, oid in findings:
            rel = path.relative_to(root)
            print(f"{rel}:{lineno}: uncited OID {oid}", file=sys.stderr)
        return 1

    print(
        f"OID citation check passed: {checked_count} OID(s) checked "
        f"across {files_with_oids} file(s)"
    )
    return 0


def main(argv: list[str]) -> int:
    root = Path(argv[1]).resolve() if len(argv) > 1 else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
