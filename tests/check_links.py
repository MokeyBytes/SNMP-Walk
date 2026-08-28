#!/usr/bin/env python3
"""Fail the build if any relative link in a markdown file does not resolve.

Every markdown file in this repository links to other files here: lessons
to each other, the README to the lessons and the cookbook, cookbook
recipes to the toolkit they use. Some of those links get written before
their targets exist, and nothing catches a stale one once a file is
renamed or removed either. This checker reads every tracked ``*.md`` file,
extracts every inline markdown link (``[text](target)``), and confirms
each relative target exists on disk, resolved against the linking file's
own directory.

Only relative targets are checked. A target with a URL scheme
(``https://``, ``mailto:``, and similar) or that is only a same-document
fragment (``#heading``) is left alone: neither is a path this repository
controls. A target combining a path and a fragment (``file.md#heading``)
has its path checked and its fragment ignored; this checker does not
parse markdown headings to validate anchors.

Links inside fenced code blocks (```` ``` ````) are not checked: those are
example output, such as a `column -t` table showing bracket-and-paren
punctuation that only looks like a link, not a real cross-reference.

Scanning is git-scoped the same way tests/check_oid_citations.py's is:
when ROOT is inside a git work tree and git is available, only tracked
files plus untracked-but-not-ignored files are scanned, so a gitignored
scratch directory can quote a broken link as evidence without failing the
build. Otherwise every ``*.md`` file under ROOT is scanned, skipping only
``.git/``.

Usage:
    check_links.py [ROOT]

ROOT defaults to the repository root, taken as the parent directory of the
directory this script lives in.

Standard library only, so this runs unmodified on a stock enterprise host.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

# [text](target) — target runs up to the first unescaped ')'. Markdown
# link targets in this repository never contain a literal ')', so this
# simple form is enough; it does not need to handle titles
# (`[text](target "title")`) because none of this repository's links use
# that form.
LINK_PATTERN = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")

FENCE_PATTERN = re.compile(r"^\s*```")


def _git_scoped_md_files(root: Path) -> list[Path] | None:
    """The *.md files git considers in scope under root: tracked plus
    untracked-but-not-ignored, as absolute paths. Returns None when root
    is not inside a git work tree or git is unavailable, so the caller
    falls back to a full walk rather than treating either as an error."""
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
                "--",
                "*.md",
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


def iter_markdown_files(root: Path) -> tuple[str, list[Path]]:
    """Return (scan_mode, files), mirroring
    check_oid_citations.py's iter_scanned_files."""
    git_files = _git_scoped_md_files(root)
    if git_files is not None:
        return "git-tracked files only, ignored paths excluded", sorted(git_files)

    files = sorted(
        path
        for path in root.rglob("*.md")
        if ".git" not in path.relative_to(root).parts
    )
    return "full filesystem walk (not a git work tree)", files


def strip_fenced_code_blocks(text: str) -> str:
    """Blank out the contents of every fenced code block (```` ``` ````),
    preserving line count so reported line numbers still point at the
    original file."""
    out_lines = []
    in_fence = False
    for line in text.splitlines():
        if FENCE_PATTERN.match(line):
            in_fence = not in_fence
            out_lines.append("")
            continue
        out_lines.append("" if in_fence else line)
    return "\n".join(out_lines)


def is_external_or_fragment_only(target: str) -> bool:
    """True for a target this checker deliberately does not resolve: one
    carrying a URL scheme (http, https, mailto, ...), or one that is only
    a same-document fragment starting with '#'."""
    if target.startswith("#"):
        return True
    return bool(urlsplit(target).scheme)


def target_path(target: str) -> str:
    """The path portion of a link target, with any #fragment removed."""
    return target.split("#", 1)[0]


def check(root: Path) -> int:
    mode_description, files = iter_markdown_files(root)

    total_links_checked = 0
    total_broken = 0
    findings: list[tuple[Path, int, str]] = []

    for path in files:
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            print(f"error: {path} is not valid UTF-8", file=sys.stderr)
            return 2
        scanned = strip_fenced_code_blocks(text)
        for lineno, line in enumerate(scanned.splitlines(), start=1):
            for match in LINK_PATTERN.finditer(line):
                target = match.group(1)
                if is_external_or_fragment_only(target):
                    continue
                rel = target_path(target)
                if not rel:
                    continue
                total_links_checked += 1
                resolved = (path.parent / rel).resolve()
                if not resolved.exists():
                    total_broken += 1
                    findings.append((path, lineno, target))

    if findings:
        for path, lineno, target in findings:
            rel = path.relative_to(root)
            print(f"{rel}:{lineno}: broken relative link {target}", file=sys.stderr)
        print(
            f"\nlink check failed ({mode_description}): "
            f"{total_broken} broken link(s) out of {total_links_checked} checked "
            f"across {len(files)} markdown file(s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"link check passed ({mode_description}): "
        f"{total_links_checked} relative link(s) checked "
        f"across {len(files)} markdown file(s)"
    )
    return 0


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def main(argv: list[str]) -> int:
    root = Path(argv[1]).resolve() if len(argv) > 1 else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
