#!/usr/bin/env python3
"""Fail the build if any numeric OID in this repository lacks a citation.

Every numeric OID printed anywhere in the repository, in a script, a
document, a fixture, a CSV, must be cited: it must equal, contain, or sit
under some ``numeric_oid`` value in ``reference/oids.csv``. That table is
the single place every OID in this repository is verified and cited;
nothing downstream is permitted to introduce one that is not attributable
to it.

When ROOT is inside a git work tree and git is available, only the files
git considers in scope are scanned: tracked files plus untracked files
that are not ignored (``git ls-files --cached --others
--exclude-standard``). A gitignored directory, such as this effort's own
working scratch, is process history, not reader-facing content, and a
fabricated OID quoted there as evidence is not a defect. When ROOT is not
a git work tree, or git is unavailable, the checker falls back to walking
every file on disk, skipping only ``.git/`` and anything that looks
binary; it does not attempt to parse ``.gitignore`` itself, since a
partial reimplementation of those semantics would be worse than an honest
fallback. Either way there is no extension allowlist: a fabricated OID in
a ``Makefile`` or a CI workflow file is exactly as much a defect as one in
a Markdown document, and the summary states which mode was used.

The scan is per line. The only line-crossing case handled is a line that
ends mid-OID, immediately followed by a line beginning with ``.`` and a
digit, the shape produced by a formatter or an editor wrapping one long
literal. Nothing else joins two lines: a scan that merges lines more
broadly can fabricate a finding that names an OID which does not appear
anywhere in the file, which is worse than missing one.

A file this checker cannot decode as UTF-8 fails the run outright, rather
than being skipped in silence; a genuinely binary file is still skipped,
but the two are counted and reported separately so they stay
distinguishable. A directory reached only through a symlink is never
descended into, matching ``rglob``, but is named in the summary rather
than passed over.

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
import os
import re
import subprocess
import sys
from pathlib import Path

# Dotted-decimal OID, rooted at 1.3.6.1 (the standard internet subtree) or
# at 1.0.8802 (LLDP-MIB's IEEE-assigned root). Requires at least seven arcs
# total under 1.3.6.1 (its four explicit arcs plus three more) or six under
# 1.0.8802 (its three explicit arcs plus three more).
OID_PATTERN = re.compile(
    r"\b(?:1\.3\.6\.1|1\.0\.8802)(?:\.\d+){3,}\b"
)

# The trailing fragment of a line that is a genuine OID root followed by
# too few arcs to match OID_PATTERN on its own (zero, one, or two, one
# short of the {3,} OID_PATTERN requires). Anything with three or more
# trailing arcs is already a complete match on its own and must not be
# joined with whatever follows on the next line: that is the legal
# instance-descendant case (e.g. ifOperStatus followed by an instance
# number on the next line), not a split OID.
SPLIT_TRAILING_FRAGMENT_PATTERN = re.compile(
    r"\b(?:1\.3\.6\.1|1\.0\.8802)(?:\.\d+){0,2}$"
)

# The continuation of a split OID at the very start of the next line: one
# or more ".<digits>" groups.
SPLIT_LEADING_CONTINUATION_PATTERN = re.compile(r"^(?:\.\d+)+")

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

WILDCARD_CHARS = set("*?[")

# How much of a file's start is sampled when deciding whether it looks
# binary (a NUL byte in this sample is treated as binary).
BINARY_SNIFF_BYTES = 8192

# Zero-width and other invisible characters, stripped from every scanned
# file before matching. Left in place, one of these inserted between two
# digits of a fabricated OID splits the regex match short, at a shorter
# and possibly cited ancestor, which is the same silent-pass failure as a
# truncated line.
INVISIBLE_CHARS = "\u200b\u200c\u200d\u2060\ufeff\xad"
_INVISIBLE_TRANSLATION = str.maketrans("", "", INVISIBLE_CHARS)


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
    with oids_csv.open(newline="", encoding="utf-8") as fh:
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


def _literal_prefix_arcs(pattern: str) -> tuple[int, ...]:
    """The literal (non-wildcard) leading arcs of an exception pattern, as
    a tuple of ints, stopping at the first arc that contains a wildcard
    character."""
    arcs: list[int] = []
    for arc in pattern.split("."):
        if arc.isdigit():
            arcs.append(int(arc))
        else:
            break
    return tuple(arcs)


def _is_descendant_of_a_cited_row(
    literal_prefix: tuple[int, ...], cited: list[tuple[tuple[int, ...], bool]]
) -> bool:
    return any(
        len(literal_prefix) >= len(candidate) and literal_prefix[: len(candidate)] == candidate
        for candidate, _table_root in cited
    )


def _validate_exception_pattern(
    pattern: str, path: Path, lineno: int, cited: list[tuple[tuple[int, ...], bool]]
) -> None:
    """Reject a wildcard exception pattern whose literal leading arcs are
    not a descendant of some row already in reference/oids.csv. A
    suppression can therefore only ever narrow something the citation
    table already vouches for, such as a specific invented column beneath
    a table_root row; it can never blanket-license a whole enterprise or
    standard subtree the way a bare arc count could. A fully literal
    pattern (no wildcard characters) needs no such check: it can only ever
    match the one OID it spells out."""
    if not any(ch in WILDCARD_CHARS for ch in pattern):
        return
    literal_prefix = _literal_prefix_arcs(pattern)
    if _is_descendant_of_a_cited_row(literal_prefix, cited):
        return
    prefix_text = ".".join(str(arc) for arc in literal_prefix) or "(none)"
    print(
        f"error: {path}:{lineno}: exception pattern {pattern!r} is refused: "
        f"its literal leading arcs ({prefix_text}) are not a descendant of "
        "any row already in reference/oids.csv, so it would license OIDs "
        "the citation table does not vouch for",
        file=sys.stderr,
    )
    sys.exit(2)


def load_exceptions(
    root: Path, cited: list[tuple[tuple[int, ...], bool]]
) -> list[str]:
    """Read reference/oid-exceptions.txt: one pattern per line, followed by
    '# a reason' on the same line. A wildcard pattern's literal leading
    arcs must descend from a row already cited in reference/oids.csv. A
    line that is only a comment, and blank lines, are ignored. Every other
    line must supply a non-empty reason, or the checker refuses to run."""
    exceptions_path = root / "reference" / "oid-exceptions.txt"
    patterns: list[str] = []
    if not exceptions_path.is_file():
        return patterns
    lines = exceptions_path.read_text(encoding="utf-8").splitlines()
    for lineno, raw_line in enumerate(lines, start=1):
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
        _validate_exception_pattern(pattern, exceptions_path, lineno, cited)
        patterns.append(pattern)
    return patterns


def _has_leading_zero_arc(oid: str) -> bool:
    """True if any arc of the OID is written with a leading zero, e.g.
    '02'. int() parsing collapses such an arc to the same value as its
    unpadded form, which would otherwise launder a fabricated OID into a
    cited one; a bare '0' is a legitimate arc (a scalar's trailing
    instance, for example) and is not affected."""
    return any(len(part) > 1 and part[0] == "0" for part in oid.split("."))


def is_cited(oid: str, cited: list[tuple[tuple[int, ...], bool]]) -> bool:
    if _has_leading_zero_arc(oid):
        return False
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


def _git_scoped_files(root: Path) -> list[Path] | None:
    """The files git considers in scope under root: tracked plus
    untracked-but-not-ignored, as absolute paths. Returns None, meaning
    "not applicable", when root is not inside a git work tree or git is
    not available on PATH at all, so the caller can fall back to the full
    walk rather than treating either case as an error.

    Asks git rather than reimplementing ignore semantics: a partial
    reimplementation of .gitignore is worse than an honest fallback. Uses
    -z (NUL-separated output) and passes root via -C rather than through a
    shell, so a repository path or a tracked file's own path containing a
    space is handled correctly."""
    try:
        probe = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--is-inside-work-tree"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    if probe.returncode != 0 or probe.stdout.strip() != "true":
        return None

    try:
        listing = subprocess.run(
            [
                "git",
                "-C",
                str(root),
                "ls-files",
                "--cached",
                "--others",
                "--exclude-standard",
                "-z",
            ],
            capture_output=True,
            check=False,
        )
    except OSError:
        return None
    if listing.returncode != 0:
        return None

    return [
        root / os.fsdecode(relative)
        for relative in listing.stdout.split(b"\x00")
        if relative
    ]


def iter_scanned_files(root: Path) -> tuple[str, list[Path]]:
    """Return (scan_mode, files). scan_mode is "git" when root is inside a
    git work tree and git is available, in which case files is exactly the
    git-scoped set from _git_scoped_files: tracked plus
    untracked-but-not-ignored, so a gitignored directory is never scanned.
    Otherwise scan_mode is "walk" and files is every file under root,
    skipping .git/, matching the checker's original behaviour. Either way
    there is no extension allowlist: an unrecognised extension, or no
    extension at all, is scanned exactly like any other text file. Whether
    a given file looks binary or fails to decode is decided when it is
    read, not here, so there is one place that answers that question
    rather than two."""
    excluded = {(root / rel).resolve() for rel in ALWAYS_EXCLUDED_RELATIVE_PATHS}
    checker_path = Path(__file__).resolve()

    git_files = _git_scoped_files(root)
    if git_files is not None:
        scan_mode = "git"
        candidates = sorted(git_files)
    else:
        scan_mode = "walk"
        candidates = sorted(root.rglob("*"))

    files: list[Path] = []
    for path in candidates:
        if not path.is_file():
            continue
        if any(part in SKIP_DIR_NAMES for part in path.relative_to(root).parts):
            continue
        resolved = path.resolve()
        if resolved == checker_path or resolved in excluded:
            continue
        files.append(path)
    return scan_mode, files


def find_symlinked_dirs(root: Path) -> list[Path]:
    """Directories under root that are symlinks. os.walk does not follow
    them by default, matching rglob, so a subtree behind one is never
    scanned; that is the right call, but a silently unscanned subtree is
    exactly the class of problem this checker exists to catch, so these
    are counted and named rather than passed over."""
    found: list[Path] = []
    for dirpath, dirnames, _filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIR_NAMES)
        for name in dirnames:
            candidate = Path(dirpath) / name
            if candidate.is_symlink():
                found.append(candidate)
    return sorted(found)


def _read_scannable_text(path: Path) -> tuple[str | None, bool]:
    """Read a file's full contents as UTF-8 text, stripping invisible
    characters so they cannot split a fabricated OID into a shorter,
    cited-looking ancestor.

    Returns (text, is_binary). text is None if the file was not scanned at
    all. is_binary distinguishes a genuinely binary file (a NUL byte in
    its first BINARY_SNIFF_BYTES), an expected and non-fatal skip, from
    every other failure to read or decode it, which is fatal: this
    checker must never wave an unreadable file through in silence.
    """
    try:
        raw = path.read_bytes()
    except OSError:
        return None, False
    if b"\x00" in raw[:BINARY_SNIFF_BYTES]:
        return None, True
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, False
    return text.translate(_INVISIBLE_TRANSLATION), False


def _split_oid_at_line_break(line: str, next_line: str) -> str | None:
    """Detect the one genuine physical-line split this checker reassembles:
    a line whose trailing token is a too-short-to-match fragment of an OID
    root, immediately followed by a line beginning with '.' and a digit,
    the shape a line-wrapped literal takes. Returns the reassembled OID
    text if this fires and the reassembly forms a complete OID, else
    None."""
    trailing_match = SPLIT_TRAILING_FRAGMENT_PATTERN.search(line.rstrip())
    if trailing_match is None:
        return None
    if len(next_line) < 2 or next_line[0] != "." or not next_line[1].isdigit():
        return None
    leading_match = SPLIT_LEADING_CONTINUATION_PATTERN.match(next_line)
    if leading_match is None:
        return None
    candidate = trailing_match.group(0) + leading_match.group(0)
    if OID_PATTERN.fullmatch(candidate) is None:
        return None
    return candidate


def check(root: Path) -> int:
    cited = load_cited_oids(root)
    exception_patterns = load_exceptions(root, cited)

    findings: list[tuple[Path, int, str]] = []
    checked_count = 0
    files_with_oids = 0
    binary_file_count = 0
    undecodable_files: list[Path] = []

    scan_mode, scanned_files = iter_scanned_files(root)

    for path in scanned_files:
        text, is_binary = _read_scannable_text(path)
        if text is None:
            if is_binary:
                binary_file_count += 1
            else:
                undecodable_files.append(path)
            continue

        lines = text.splitlines()
        file_had_oid = False
        for i, line in enumerate(lines):
            if i + 1 < len(lines):
                split_oid = _split_oid_at_line_break(line, lines[i + 1])
                if split_oid is not None:
                    checked_count += 1
                    file_had_oid = True
                    if not is_cited(split_oid, cited) and not is_excepted(
                        split_oid, exception_patterns
                    ):
                        findings.append((path, i + 1, split_oid))
            for match in OID_PATTERN.finditer(line):
                oid = match.group(0)
                checked_count += 1
                file_had_oid = True
                if is_cited(oid, cited):
                    continue
                if is_excepted(oid, exception_patterns):
                    continue
                findings.append((path, i + 1, oid))
        if file_had_oid:
            files_with_oids += 1

    symlinked_dirs = find_symlinked_dirs(root)
    mode_description = (
        "git-tracked files only, ignored paths excluded"
        if scan_mode == "git"
        else "full filesystem walk, no git work tree found"
    )

    if findings or undecodable_files:
        print(
            f"OID citation check FAILED ({mode_description}): "
            f"{len(findings)} uncited OID(s), "
            f"{len(undecodable_files)} file(s) could not be decoded\n",
            file=sys.stderr,
        )
        for path, lineno, oid in findings:
            rel = path.relative_to(root)
            print(f"{rel}:{lineno}: uncited OID {oid}", file=sys.stderr)
        if undecodable_files:
            print(
                "\nfile(s) that could not be decoded as UTF-8, and were "
                "therefore not scanned:",
                file=sys.stderr,
            )
            for path in undecodable_files:
                print(f"  {path.relative_to(root)}", file=sys.stderr)
        return 1

    print(
        f"OID citation check passed ({mode_description}): "
        f"{checked_count} OID(s) checked "
        f"across {files_with_oids} file(s) "
        f"({len(exception_patterns)} exception(s) active, "
        f"{binary_file_count} binary file(s) skipped, "
        f"{len(symlinked_dirs)} symlinked director"
        f"{'y' if len(symlinked_dirs) == 1 else 'ies'} not descended into)"
    )
    for path in symlinked_dirs:
        print(f"  symlinked directory not scanned: {path.relative_to(root)}")
    return 0


def main(argv: list[str]) -> int:
    root = Path(argv[1]).resolve() if len(argv) > 1 else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
