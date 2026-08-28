#!/usr/bin/env python3
"""Fail the build if any numeric OID in this repository lacks a citation.

Every numeric OID printed anywhere in the repository, in a script, a
document, a fixture, a CSV, must be cited: it must equal, contain, or sit
under some ``numeric_oid`` value in ``reference/oids.csv``. That table is
the single place every OID in this repository is verified and cited;
nothing downstream is permitted to introduce one that is not attributable
to it.

Every file in the repository is scanned by default, except ``.git/`` and
anything that looks binary. There is no extension allowlist: a fabricated
OID in a ``Makefile`` or a CI workflow file is exactly as much a defect as
one in a Markdown document.

Usage:
    check_oid_citations.py [ROOT]

ROOT defaults to the repository root, taken as the parent directory of the
directory this script lives in (i.e. the directory containing both
``reference/`` and ``tests/``). Tests pass an explicit ROOT so they can
point the checker at a throwaway directory instead.

Standard library only, so this runs unmodified on a stock enterprise host.
"""

from __future__ import annotations

import bisect
import csv
import fnmatch
import re
import sys
from pathlib import Path

# Dotted-decimal OID, rooted at 1.3.6.1 (the standard internet subtree) or
# at 1.0.8802 (LLDP-MIB's IEEE-assigned root). Requires at least seven arcs
# total under 1.3.6.1 (its four explicit arcs plus three more) or six under
# 1.0.8802 (its three explicit arcs plus three more).
OID_PATTERN = re.compile(
    r"\b(?:1\.3\.6\.1|1\.0\.8802)(?:\.\d+){3,}\b"
)

TRUE_STRINGS = {"yes", "true", "1"}

# Always excluded from scanning, regardless of the exceptions file: the
# citation table and the exceptions file record OIDs about OIDs, not OIDs
# printed to a reader, and this script's own regex source is not a citable
# literal either.
ALWAYS_EXCLUDED_RELATIVE_PATHS = {
    "reference/oids.csv",
    "reference/oid-exceptions.txt",
}

# Directories never descended into, independent of the exceptions file.
SKIP_DIR_NAMES = {".git"}

# A wildcard exception pattern must carry at least this many literal
# (non-wildcard) leading arcs, so a pattern like '*' or '1.*' cannot
# blanket-suppress the checker across the whole enterprise arc.
MIN_LITERAL_LEADING_ARCS = 6

WILDCARD_CHARS = set("*?[")

# How much of a file to sample when deciding whether it looks binary.
BINARY_SNIFF_BYTES = 8192


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def load_cited_oids(root: Path) -> list[tuple[tuple[int, ...], bool]]:
    """Read reference/oids.csv and return each numeric_oid as a tuple of
    ints paired with whether the row is flagged table_root=yes, so
    descendant matching is a tuple-prefix comparison and table roots can be
    treated differently from ordinary leaves."""
    oids_csv = root / "reference" / "oids.csv"
    if not oids_csv.is_file():
        print(f"error: {oids_csv} does not exist", file=sys.stderr)
        sys.exit(2)

    cited: list[tuple[tuple[int, ...], bool]] = []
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
                oid_tuple = tuple(int(part) for part in value.split("."))
            except ValueError:
                print(
                    f"error: {oids_csv} has a non-numeric numeric_oid: {value!r}",
                    file=sys.stderr,
                )
                sys.exit(2)
            table_root = (row.get("table_root") or "").strip().lower() in TRUE_STRINGS
            cited.append((oid_tuple, table_root))
    return cited


def _validate_exception_pattern(pattern: str, path: Path, lineno: int) -> None:
    """Reject a wildcard exception pattern with too few literal leading
    arcs, so an entry like '*' or '1.*' cannot silently disarm the checker.
    A fully literal pattern (no wildcard characters) needs no such check:
    it can only ever match the one OID it spells out."""
    if not any(ch in WILDCARD_CHARS for ch in pattern):
        return
    literal_leading = 0
    for arc in pattern.split("."):
        if arc.isdigit():
            literal_leading += 1
        else:
            break
    if literal_leading < MIN_LITERAL_LEADING_ARCS:
        print(
            f"error: {path}:{lineno}: exception pattern {pattern!r} has only "
            f"{literal_leading} literal leading arc(s) before a wildcard; "
            f"at least {MIN_LITERAL_LEADING_ARCS} are required",
            file=sys.stderr,
        )
        sys.exit(2)


def load_exceptions(root: Path) -> list[str]:
    """Read reference/oid-exceptions.txt: one pattern per line, followed by
    '# a reason' on the same line. A wildcard pattern must carry at least
    MIN_LITERAL_LEADING_ARCS literal leading arcs. A line that is only a
    comment, and blank lines, are ignored. Every other line must supply a
    non-empty reason, or the checker refuses to run."""
    exceptions_path = root / "reference" / "oid-exceptions.txt"
    patterns: list[str] = []
    if not exceptions_path.is_file():
        return patterns
    for lineno, raw_line in enumerate(exceptions_path.read_text().splitlines(), start=1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if "#" not in line:
            print(
                f"error: {exceptions_path}:{lineno}: exception entry has no "
                f"reason (expected 'PATTERN  # reason'): {raw_line!r}",
                file=sys.stderr,
            )
            sys.exit(2)
        pattern_part, reason_part = line.split("#", 1)
        pattern = pattern_part.strip()
        reason = reason_part.strip()
        if not reason:
            print(
                f"error: {exceptions_path}:{lineno}: exception entry has an "
                f"empty reason: {raw_line!r}",
                file=sys.stderr,
            )
            sys.exit(2)
        _validate_exception_pattern(pattern, exceptions_path, lineno)
        patterns.append(pattern)
    return patterns


def is_cited(oid: str, cited: list[tuple[tuple[int, ...], bool]]) -> bool:
    try:
        parts = tuple(int(part) for part in oid.split("."))
    except ValueError:
        return False
    for candidate, table_root in cited:
        if table_root:
            # A table root only licenses its own ancestors, never an
            # invented descendant beneath it (there is no real column
            # list to check a descendant against).
            if candidate[: len(parts)] == parts:
                return True
            continue
        if parts[: len(candidate)] == candidate or candidate[: len(parts)] == parts:
            return True
    return False


def is_excepted(oid: str, exception_patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(oid, pattern) for pattern in exception_patterns)


def _looks_binary(path: Path) -> bool:
    """A file is treated as binary, and skipped, if a sample of its start
    contains a NUL byte or fails to decode as UTF-8."""
    try:
        with path.open("rb") as fh:
            chunk = fh.read(BINARY_SNIFF_BYTES)
    except OSError:
        return True
    if b"\x00" in chunk:
        return True
    try:
        chunk.decode("utf-8")
    except UnicodeDecodeError:
        return True
    return False


def iter_scanned_files(root: Path):
    """Walk every file under root, skipping .git/ and anything that looks
    binary. There is no extension allowlist: an unrecognised extension, or
    no extension at all, is scanned exactly like any other text file."""
    excluded = {(root / rel).resolve() for rel in ALWAYS_EXCLUDED_RELATIVE_PATHS}
    checker_path = Path(__file__).resolve()
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        if any(part in SKIP_DIR_NAMES for part in path.relative_to(root).parts):
            continue
        resolved = path.resolve()
        if resolved == checker_path or resolved in excluded:
            continue
        if _looks_binary(path):
            continue
        yield path


def _joined_with_line_starts(text: str) -> tuple[str, list[int]]:
    """Strip each physical line and concatenate them with no separator, so
    an OID wrapped across a line break by a formatter or an editor still
    forms one continuous literal. Returns the joined text plus, for each
    original line, the offset in the joined text where that line begins,
    so a match's start offset can be mapped back to a 1-based line number."""
    parts: list[str] = []
    line_starts: list[int] = []
    offset = 0
    for line in text.splitlines():
        stripped = line.strip()
        line_starts.append(offset)
        parts.append(stripped)
        offset += len(stripped)
    return "".join(parts), line_starts


def _line_number_for_offset(line_starts: list[int], pos: int) -> int:
    return bisect.bisect_right(line_starts, pos)


def check(root: Path) -> int:
    cited = load_cited_oids(root)
    exception_patterns = load_exceptions(root)

    findings: list[tuple[Path, int, str]] = []
    checked_count = 0
    files_with_oids = 0

    for path in sorted(iter_scanned_files(root)):
        try:
            text = path.read_text(errors="strict")
        except (UnicodeDecodeError, OSError):
            continue

        joined, line_starts = _joined_with_line_starts(text)
        file_had_oid = False
        for match in OID_PATTERN.finditer(joined):
            oid = match.group(0)
            lineno = _line_number_for_offset(line_starts, match.start())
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
        f"across {files_with_oids} file(s) "
        f"({len(exception_patterns)} exception(s) active)"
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
