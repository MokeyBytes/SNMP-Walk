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

Finding no markdown file at all is a failure, not a silent pass: a check
that reports success having examined nothing has failed
(CONTEXT.md's definition of "check", decision 96), the same rule
tests/check_reference_tables.py and tests/check_external_urls.py already
enforce for their own empty-result case.

Usage:
    check_links.py [ROOT]

ROOT defaults to the repository root, taken as the parent directory of the
directory this script lives in.

Standard library only, so this runs unmodified on a stock enterprise host.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests._scan_scope import scan_scope

# [text](target) — target runs up to the first unescaped ')'. Markdown
# link targets in this repository never contain a literal ')', so this
# simple form is enough; it does not need to handle titles
# (`[text](target "title")`) because none of this repository's links use
# that form.
LINK_PATTERN = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")

FENCE_PATTERN = re.compile(r"^\s*```")


def iter_markdown_files(root: Path) -> tuple[str, list[Path]]:
    """Return (mode_description, files): every tracked or
    untracked-but-not-ignored *.md file under root, or (when root is not
    a git work tree) every *.md file found by a full filesystem walk.
    Delegates the git-vs-walk decision to tests/_scan_scope.py, shared
    with check_oid_citations.py's own iter_scanned_files (decision 71)."""
    return scan_scope(root, ".md")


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


class AncestorUnreadableError(Exception):
    """Raised when a directory component of a link target cannot be read
    at all (a permissions problem, typically), as distinct from a
    component that is readable but genuinely does not contain the name
    being looked for. decision 34 draws exactly this line for a file this
    checker cannot decode; the same distinction applies here: an
    unreadable ancestor is an error in the environment, not evidence that
    the link is broken."""


def exists_case_sensitive(path: Path, root: Path) -> bool:
    """Like Path.exists(), except case-sensitive on every platform.
    Path.exists() alone is case-insensitive on a case-insensitive
    filesystem (macOS's default, notably: 'docs/Intro.md' is found by a
    link written 'docs/intro.md'), which would let a case-mismatched
    link pass a contributor's own local run and then break on the Linux
    CI runner and in GitHub's own case-sensitive renderer.

    Case is verified only for components under root: this checker owns
    the repository's own tree, not the mount point or checkout directory
    it happens to be sitting under, so a root invoked under a different
    case (or a case-insensitive filesystem's own idea of root's spelling)
    must not make every correctly-cased link inside it look broken.
    Everything above root is trusted via the ordinary, case-insensitive
    Path.exists() contract instead.

    Raises AncestorUnreadableError, rather than returning False, when a
    directory component under root cannot be listed at all: that is a
    reason this checker cannot answer the question, not evidence the
    link is broken (decision 34)."""
    resolved = path.resolve()
    root_resolved = root.resolve()
    try:
        relative_parts = resolved.relative_to(root_resolved).parts
    except ValueError:
        # The target resolves outside root entirely (a symlink, or a
        # '../..' that escapes the tree this checker owns): this
        # checker has no case authority there, so fall back to the
        # ordinary, case-insensitive check.
        return resolved.exists()

    if not root_resolved.is_dir():
        return False
    current = root_resolved
    for part in relative_parts:
        try:
            names = {entry.name for entry in current.iterdir()}
        except OSError as exc:
            raise AncestorUnreadableError(f"{current}: {exc}") from exc
        if part not in names:
            return False
        current = current / part
    return True


def check(root: Path) -> int:
    mode_description, files = iter_markdown_files(root)

    if not files:
        print(
            "link check FAILED: no markdown file(s) found "
            f"under {root} ({mode_description}); an empty result must never "
            "pass as a clean run",
            file=sys.stderr,
        )
        return 1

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
                try:
                    found = exists_case_sensitive(resolved, root)
                except AncestorUnreadableError as exc:
                    print(f"error: {path}:{lineno}: {exc}", file=sys.stderr)
                    return 2
                if not found:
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
