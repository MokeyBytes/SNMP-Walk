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

from tests._scan_scope import scan_scope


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

            self.assertIn("git", mode.lower())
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

    def test_pathspec_narrows_the_git_listing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "# hi\n")
            _write(root / "notes.txt", "hi\n")
            _init_and_commit(root)

            _, files = scan_scope(root, "*.md")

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

            self.assertIn("walk", mode.lower())
            # The walk fallback yields every path rglob() finds, files and
            # directories alike (matching check_oid_citations.py's own
            # pre-extraction behaviour): a caller that cares filters
            # is_file() itself, downstream.
            relatives = {f.relative_to(root) for f in files}
            self.assertIn(Path("a.txt"), relatives)
            self.assertIn(Path("sub/b.txt"), relatives)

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

    def test_pathspec_narrows_the_walk_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "# hi\n")
            _write(root / "notes.txt", "hi\n")

            _, files = scan_scope(root, "*.md")

            self.assertEqual(
                sorted(f.relative_to(root) for f in files), [Path("README.md")]
            )


if __name__ == "__main__":
    unittest.main()
