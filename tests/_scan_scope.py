"""The one place this repository's checkers decide which files to scan.

tests/check_links.py and tests/check_oid_citations.py each independently
asked git the same question -- "which files are in scope under this
root, tracked plus untracked-but-not-ignored" -- with the same
subprocess dance and the same full-filesystem-walk fallback for when
root isn't a git work tree at all (decision 38). Decision 71 records
this repository already paying for that duplication once: the walk's own
copy of the underlying normalisation rule drifted from the fix history
of the other. This module is the one home for the git-vs-walk decision,
so a future correction to it lands once.

Not a general-purpose git wrapper: it answers exactly the question these
two checkers ask, nothing more.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

GIT_MODE_DESCRIPTION = "git-tracked files only, ignored paths excluded"
WALK_MODE_DESCRIPTION = "full filesystem walk (not a git work tree)"

SKIP_DIR_NAMES = {".git", "__pycache__", ".pytest_cache"}

# Paths (relative to root) the walk fallback prunes outright, on top of
# SKIP_DIR_NAMES. The fallback fires exactly where a real working copy
# exists but git itself cannot answer -- a dubious-ownership refusal, a
# worktree whose .git file points outside a container mount (decision
# 84, decision 97) -- and a real working copy has grown a virtualenv and
# possibly fetched MIB content. This is not a .gitignore reimplementation
# (decision 38 rejected that): it is a short, named list of the specific
# directories this repository's own .gitignore describes that a walk can
# actually reach, so the fallback does not hand a linter or a citation
# scan hundreds of files this repository did not write.
SKIP_RELATIVE_PATHS = {
    Path(".venv"),
    Path("lab/.venv"),
    Path("lab/run"),
    Path("mibs/downloaded"),
}


def _is_skipped(relative: Path) -> bool:
    if set(relative.parts) & SKIP_DIR_NAMES:
        return True
    return any(relative == skip or skip in relative.parents for skip in SKIP_RELATIVE_PATHS)


def _git_scoped_files(root: Path, suffix: str | None) -> list[Path] | None:
    """The files git considers in scope under root: tracked plus
    untracked-but-not-ignored, as absolute paths, optionally narrowed to
    a file suffix (e.g. ".md"). Returns None, meaning "not applicable",
    when root is not inside a git work tree or git is not available on
    PATH at all, so the caller can fall back to a full walk rather than
    treating either case as an error.

    Asks git rather than reimplementing ignore semantics: a partial
    reimplementation of .gitignore is worse than an honest fallback. Uses
    -z (NUL-separated output) and passes root via -C rather than through
    a shell, so a repository path or a tracked file's own path containing
    a space is handled correctly.
    """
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

    cmd = [
        "git",
        "-C",
        str(root),
        "ls-files",
        "--cached",
        "--others",
        "--exclude-standard",
        "-z",
    ]
    if suffix is not None:
        cmd += ["--", f"*{suffix}"]

    try:
        listing = subprocess.run(cmd, capture_output=True, check=False)
    except OSError:
        return None
    if listing.returncode != 0:
        return None

    return [
        root / os.fsdecode(relative)
        for relative in listing.stdout.split(b"\x00")
        if relative
    ]


def scan_scope(root: Path, suffix: str | None = None) -> tuple[str, list[Path]]:
    """The files in scope under root, sorted: git-tracked plus
    untracked-but-not-ignored when root is inside a git work tree and git
    is available, or every file found by a full filesystem walk
    otherwise (skipping SKIP_DIR_NAMES and SKIP_RELATIVE_PATHS -- see
    their docstrings). suffix, when given, is a plain file-extension
    string such as ".md"; omit it, or pass None, to scan every file.

    Both modes return files only, never directories: git ls-files can
    never name one, and the walk fallback filters to is_file() so a
    caller never has to guess which mode it is looking at before it can
    call read_text() safely.

    Returns (mode_description, files). A caller building its own summary
    line embeds mode_description directly rather than re-deriving it, so
    the git-vs-walk wording stays in one place.
    """
    git_files = _git_scoped_files(root, suffix)
    if git_files is not None:
        return GIT_MODE_DESCRIPTION, sorted(f for f in git_files if f.is_file())

    files = sorted(
        path
        for path in root.rglob("*")
        if path.is_file()
        and (suffix is None or path.suffix == suffix)
        and not _is_skipped(path.relative_to(root))
    )
    return WALK_MODE_DESCRIPTION, files
