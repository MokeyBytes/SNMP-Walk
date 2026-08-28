"""Tests for tests/_scan_scope.py, the shared git-vs-walk scan-scope logic
factored out of tests/check_links.py and tests/check_oid_citations.py
(decision 71).

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests._scan_scope import GIT_MODE_DESCRIPTION, WALK_MODE_DESCRIPTION, scan_scope


def _write(path: Path, content: str = "") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _git_env() -> dict:
    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    return env


def _run_git(args, cwd: Path, env: dict) -> None:
    result = subprocess.run(
        ["git", *args], cwd=str(cwd), env=env,
        capture_output=True, text=True, timeout=30, check=False,
    )
    assert result.returncode == 0, f"git {' '.join(args)} failed: {result.stdout}{result.stderr}"


def _init_and_commit(root: Path) -> None:
    env = _git_env()
    _run_git(["init", "-q"], root, env)
    _run_git(["add", "-A"], root, env)
    _run_git(
        ["-c", "user.email=builder@example.com", "-c", "user.name=Builder",
         "commit", "-q", "-m", "fixture"],
        root, env,
    )


class GitModeTests(unittest.TestCase):
    def test_tracked_files_are_returned_with_the_git_mode_description(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "# hi\n")
            _write(root / "notes.txt", "hi\n")
            _init_and_commit(root)

            mode, files = scan_scope(root)

            # Not assertIn("git", mode.lower()): WALK_MODE_DESCRIPTION
            # also contains the substring "git" ("not a git work tree"),
            # so that assertion is satisfied even by a mutation that
            # deletes git mode outright and always falls back to the walk
            # (the exact shape of finding S6, reappearing in the fix for
            # it -- see decisions.md, "review round 1" finding A10).
            self.assertEqual(mode, GIT_MODE_DESCRIPTION)
            self.assertEqual(
                sorted(f.relative_to(root) for f in files),
                [Path("README.md"), Path("notes.txt")],
            )

    def test_gitignored_files_are_excluded(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / ".gitignore", "scratch/\n")
            _write(root / "scratch" / "notes.md", "ignored\n")
            _write(root / "README.md", "# hi\n")
            _init_and_commit(root)

            _, files = scan_scope(root)

            relatives = {f.relative_to(root) for f in files}
            self.assertNotIn(Path("scratch/notes.md"), relatives)
            self.assertIn(Path("README.md"), relatives)

    def test_suffix_narrows_the_git_listing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "# hi\n")
            _write(root / "notes.txt", "hi\n")
            _init_and_commit(root)

            _, files = scan_scope(root, ".md")

            self.assertEqual(
                sorted(f.relative_to(root) for f in files), [Path("README.md")]
            )


class WalkFallbackTests(unittest.TestCase):
    def test_non_git_directory_falls_back_to_a_full_walk(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "a.txt", "hi\n")
            _write(root / "sub" / "b.txt", "hi\n")
            # Deliberately no git init: this directory is not a work tree.

            mode, files = scan_scope(root)

            self.assertEqual(mode, WALK_MODE_DESCRIPTION)
            relatives = {f.relative_to(root) for f in files}
            self.assertIn(Path("a.txt"), relatives)
            self.assertIn(Path("sub/b.txt"), relatives)

    def test_walk_fallback_returns_files_only_not_directories(self):
        # Git mode can never return a directory (git ls-files only ever
        # names files); the walk fallback used to return whatever rglob()
        # found, files and directories alike, pushing the is_file() filter
        # onto every caller. check_links.py never added that filter, so a
        # directory that happened to be named "*.md" crashed it on
        # read_text(). Both modes now return the same kind of thing.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "a.txt", "hi\n")
            (root / "empty-dir.txt").mkdir()

            _, files = scan_scope(root)

            relatives = {f.relative_to(root) for f in files}
            self.assertIn(Path("a.txt"), relatives)
            self.assertNotIn(Path("empty-dir.txt"), relatives)

    def test_walk_fallback_skips_the_git_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "a.txt", "hi\n")
            _write(root / ".git" / "HEAD", "ref: refs/heads/main\n")
            # No git init here either: a bare ".git"-looking directory
            # under a root that is not itself a work tree still must not
            # be descended into by the fallback.

            _, files = scan_scope(root)

            relatives = {f.relative_to(root) for f in files}
            self.assertNotIn(Path(".git/HEAD"), relatives)
            self.assertIn(Path("a.txt"), relatives)

    def test_walk_fallback_prunes_known_ignorable_directories(self):
        # decision 97: the fallback fires precisely where a real working
        # copy exists (a dubious-ownership refusal, a worktree whose .git
        # file points outside a container mount), and a real working copy
        # has a virtualenv. Without pruning these, the fallback hands a
        # linter hundreds of vendored files it does not own.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "real.py", "x = 1\n")
            _write(root / ".venv" / "lib" / "vendored.py", "y = 2\n")
            _write(root / "lab" / ".venv" / "lib" / "vendored.py", "z = 3\n")
            _write(root / "mibs" / "downloaded" / "SOME-MIB.my", "-- fetched\n")

            _, files = scan_scope(root)

            relatives = {f.relative_to(root) for f in files}
            self.assertIn(Path("real.py"), relatives)
            self.assertNotIn(Path(".venv/lib/vendored.py"), relatives)
            self.assertNotIn(Path("lab/.venv/lib/vendored.py"), relatives)
            self.assertNotIn(Path("mibs/downloaded/SOME-MIB.my"), relatives)

    def test_suffix_narrows_the_walk_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "# hi\n")
            _write(root / "notes.txt", "hi\n")

            _, files = scan_scope(root, ".md")

            self.assertEqual(
                sorted(f.relative_to(root) for f in files), [Path("README.md")]
            )


if __name__ == "__main__":
    unittest.main()
