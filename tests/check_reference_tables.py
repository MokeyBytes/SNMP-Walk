#!/usr/bin/env python3
"""Fail the build if either reference table is not a well-formed table.

reference/oids.csv and reference/enums.csv are the repository's citation
layer: every OID printed anywhere traces back to a row here
(check_oid_citations.py enforces that), but nothing before this checker
ever confirmed the table itself parses as a table. Decision 100: a row in
reference/oids.csv carried an unquoted comma inside its ``meaning`` field,
which shifted every column after it one place to the right -- the row's
``confidence`` read as a fragment of its own prose and its ``source_url``
read as the word "high" -- and every existing gate stayed green, because
none of them read the file as a table with a fixed shape. It took GitHub
refusing to render the file to surface it.

This checker parses both files with the standard library's ``csv`` module
(never a manual ``split(",")``, which is exactly what let the defect
through unseen) and checks, for every data row:

* it has exactly as many fields as the header;
* ``confidence`` (reference/oids.csv only) is a value this repository's
  own data actually uses -- ``high`` is the only one found by inspecting
  every row (see ALLOWED_CONFIDENCE below);
* ``table_root`` (reference/oids.csv only) is ``yes`` or ``no`` --
  inspecting the file found no third value and no table OID ever stored
  in this column, so that is the whole domain;
* ``source_url`` (both files) parses as an ``http://`` or ``https://``
  URL with a non-empty host;
* ``numeric_oid`` (reference/oids.csv only) is a dotted sequence of
  non-negative integers with no leading-zero arc;
* ``(mib_module, object_name)`` is unique within reference/oids.csv, and
  ``(mib_module, object_name, value)`` is unique within
  reference/enums.csv -- enums.csv legitimately repeats
  ``(mib_module, object_name)`` once per label an object can take, so
  that pair alone is not the right key there.

Both files' headers are checked against the exact column set this
checker expects; an added, removed, or renamed column is a finding of its
own; row values are read from the file's own header rather than by
position, so a checker run against a header that still matches keeps
working even if a future edit reorders the columns.

Scanning is git-scoped the same way tests/check_oid_citations.py's is
(tests/_scan_scope.py): only reference/oids.csv and reference/enums.csv
as git considers them in scope are examined. Either file missing from
that scope -- deleted, or newly gitignored -- is a finding, not a silent
skip, and a file with zero data rows is a finding too: a check that
reports success having examined nothing has failed, not passed
(CONTEXT.md's definition of "check", decision 96).

Usage:
    check_reference_tables.py [ROOT]

ROOT defaults to the repository root, taken as the parent directory of the
directory this script lives in. Tests pass an explicit ROOT so they can
point the checker at a throwaway directory instead.

Standard library only, so this runs unmodified on a stock enterprise host.
"""

from __future__ import annotations

import csv
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests._scan_scope import scan_scope

# The only confidence grade any row in reference/oids.csv actually carries
# today, found by inspecting every row's value directly rather than
# assumed from the glossary, which does not enumerate a fixed set. A
# genuinely new grade is a data decision for whoever adds it, made here
# alongside the row, not invented by this checker.
ALLOWED_CONFIDENCE = frozenset({"high"})

# The whole domain of reference/oids.csv's table_root column, likewise
# found by inspecting every row: every row reads "yes" or "no", never a
# table OID or anything else.
ALLOWED_TABLE_ROOT = frozenset({"yes", "no"})

REFERENCE_FILES = {
    "reference/oids.csv": {
        "columns": frozenset(
            {
                "mib_module",
                "object_name",
                "numeric_oid",
                "syntax",
                "indexed_by",
                "meaning",
                "confidence",
                "source_url",
                "table_root",
            }
        ),
        "key_columns": ("mib_module", "object_name"),
    },
    "reference/enums.csv": {
        "columns": frozenset(
            {"mib_module", "object_name", "value", "label", "source_url"}
        ),
        "key_columns": ("mib_module", "object_name", "value"),
    },
}


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def is_valid_numeric_oid(value: str) -> bool:
    """True for a dotted sequence of non-negative integers with no
    leading-zero arc (an arc written '02' is not the same OID as '2' but
    int() parsing would collapse the two, so it is rejected as malformed
    rather than silently accepted)."""
    if "." not in value:
        return False
    for arc in value.split("."):
        if not arc.isdigit():
            return False
        if len(arc) > 1 and arc[0] == "0":
            return False
    return True


def is_valid_url(value: str) -> bool:
    """True for a value that parses as an absolute http(s) URL with a
    non-empty host."""
    try:
        parts = urlsplit(value)
    except ValueError:
        return False
    return parts.scheme in ("http", "https") and bool(parts.netloc)


def iter_reference_files(root: Path) -> tuple[str, dict[str, Path]]:
    """Return (mode_description, found): found maps each relative path in
    REFERENCE_FILES that git considers in scope under root to its absolute
    Path. A file present on disk but out of scope (gitignored, untracked
    and ignored) is treated exactly like one that does not exist: this
    checker examines what the repository actually ships, not the working
    directory's incidental contents."""
    mode_description, candidates = scan_scope(root, ".csv")
    found: dict[str, Path] = {}
    for path in candidates:
        rel = path.relative_to(root).as_posix()
        if rel in REFERENCE_FILES:
            found[rel] = path
    return mode_description, found


def _read_rows(path: Path) -> tuple[list[str], list[list[str]]] | None:
    """Parse path with the standard library's csv module. Returns (header,
    rows) or None if the file could not be decoded at all. Never uses
    DictReader for the row-shape check: DictReader silently pads a short
    row with None and files a long row's extra values under a None key
    instead of raising, which is exactly the shape of the defect this
    checker exists to catch (decision 100) -- reading raw lists first is
    what makes a field-count mismatch visible at all."""
    try:
        with path.open(newline="", encoding="utf-8") as fh:
            reader = csv.reader(fh)
            try:
                header = next(reader)
            except StopIteration:
                return [], []
            rows = list(reader)
    except (OSError, UnicodeDecodeError):
        return None
    return header, rows


def check_file(rel: str, path: Path) -> tuple[list[str], int]:
    """Validate one reference table. Returns (findings, data_row_count).
    Each finding is a single formatted string, already prefixed with
    ``rel:lineno:``."""
    schema = REFERENCE_FILES[rel]
    findings: list[str] = []

    parsed = _read_rows(path)
    if parsed is None:
        return [f"{rel}: could not be read/decoded as UTF-8 CSV"], 0
    header, rows = parsed

    if not header:
        return [f"{rel}: has no header row (file is empty)"], 0

    header_set = frozenset(header)
    if header_set != schema["columns"]:
        missing = sorted(schema["columns"] - header_set)
        extra = sorted(header_set - schema["columns"])
        detail = []
        if missing:
            detail.append(f"missing {missing}")
        if extra:
            detail.append(f"unexpected {extra}")
        findings.append(f"{rel}: header does not match the expected columns (" + ", ".join(detail) + ")")
        # The column layout cannot be trusted enough to validate
        # individual fields by name; still worth reporting the file's
        # field-count mismatches below, keyed positionally against
        # whatever header it does have.

    header_len = len(header)
    key_columns = schema["key_columns"]
    seen_keys: dict[tuple[str, ...], int] = {}
    data_row_count = 0

    for offset, row in enumerate(rows):
        lineno = offset + 2  # +1 for the header, +1 for 1-based numbering
        data_row_count += 1
        if len(row) != header_len:
            findings.append(
                f"{rel}:{lineno}: row has {len(row)} field(s), header declares "
                f"{header_len}: {row!r}"
            )
            continue
        if header_set != schema["columns"]:
            # Column identity is already unreliable for this file; skip
            # the by-name checks below rather than validate against the
            # wrong column.
            continue

        record = dict(zip(header, row))

        if "numeric_oid" in schema["columns"]:
            value = record["numeric_oid"]
            if not is_valid_numeric_oid(value):
                findings.append(f"{rel}:{lineno}: numeric_oid {value!r} is not a dotted sequence of non-negative integers")

        if "confidence" in schema["columns"]:
            value = record["confidence"]
            if value not in ALLOWED_CONFIDENCE:
                findings.append(
                    f"{rel}:{lineno}: confidence {value!r} is not one of "
                    f"{sorted(ALLOWED_CONFIDENCE)}"
                )

        if "table_root" in schema["columns"]:
            value = record["table_root"]
            if value not in ALLOWED_TABLE_ROOT:
                findings.append(
                    f"{rel}:{lineno}: table_root {value!r} is not one of "
                    f"{sorted(ALLOWED_TABLE_ROOT)}"
                )

        if "source_url" in schema["columns"]:
            value = record["source_url"]
            if not is_valid_url(value):
                findings.append(f"{rel}:{lineno}: source_url {value!r} does not look like a URL")

        key = tuple(record[col] for col in key_columns)
        if key in seen_keys:
            findings.append(
                f"{rel}:{lineno}: duplicate {key_columns} {key!r}, "
                f"first seen at line {seen_keys[key]}"
            )
        else:
            seen_keys[key] = lineno

    if data_row_count == 0:
        findings.append(f"{rel}: has a header but no data rows; a file examined nothing must fail, not pass")

    return findings, data_row_count


def check(root: Path) -> int:
    mode_description, found = iter_reference_files(root)

    all_findings: list[str] = []
    total_rows = 0
    missing = sorted(set(REFERENCE_FILES) - set(found))
    for rel in missing:
        all_findings.append(f"{rel}: not found in scope ({mode_description})")

    for rel in sorted(found):
        findings, data_row_count = check_file(rel, found[rel])
        all_findings.extend(findings)
        total_rows += data_row_count

    if not found:
        print(
            "reference table check FAILED: no reference table file(s) found "
            f"under {root} ({mode_description}); an empty result must never "
            "pass as a clean run",
            file=sys.stderr,
        )
        return 1

    if all_findings:
        print(
            f"reference table check FAILED ({mode_description}): "
            f"{len(all_findings)} finding(s)\n",
            file=sys.stderr,
        )
        for finding in all_findings:
            print(finding, file=sys.stderr)
        return 1

    print(
        f"reference table check passed ({mode_description}): "
        f"{len(found)} file(s), {total_rows} data row(s) checked"
    )
    for rel in sorted(found):
        print(f"  {rel}: ok")
    return 0


def main(argv: list[str]) -> int:
    root = Path(argv[1]).resolve() if len(argv) > 1 else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
