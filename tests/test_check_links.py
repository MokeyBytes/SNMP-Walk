"""Tests for the relative-link checker.

The checker's seam is its exit status and stdout/stderr, invoked as a
subprocess against a repository root, the same seam
tests/test_check_oid_citations.py already uses for the citation checker.
These tests build small throwaway repository trees under a temp directory,
rather than depending on the real documentation set's current link count.

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = Path(__file__).resolve().parent / "check_links.py"


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _run_checker(root: Path):
    return subprocess.run(
        [sys.executable, str(CHECKER), str(root)],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )


class RelativeLinkResolutionTests(unittest.TestCase):
    def test_link_to_an_existing_file_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "target.md", "# Target\n")
            _write(root / "README.md", "See [target](target.md).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_link_to_a_missing_file_fails_and_names_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "See [ghost](docs/09-does-not-exist.md).\n")
            result = _run_checker(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("README.md", result.stdout + result.stderr)
            self.assertIn("docs/09-does-not-exist.md", result.stdout + result.stderr)

    def test_link_resolved_relative_to_the_linking_files_own_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "lib" / "snmp_common.sh", "# real file\n")
            _write(
                root / "use-cases" / "interfaces" / "README.md",
                "See [lib](../../lib/snmp_common.sh).\n",
            )
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_link_to_an_existing_directory_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir(parents=True)
            _write(root / "scripts" / "port-audit.sh", "# placeholder\n")
            _write(root / "README.md", "See [scripts](scripts/).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class LinkTargetsIgnoredTests(unittest.TestCase):
    def test_external_http_link_is_not_checked_against_the_filesystem(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "See [RFC](https://www.rfc-editor.org/rfc/rfc2578.txt).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_mailto_link_is_not_checked_against_the_filesystem(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "Contact [us](mailto:nobody@example.invalid).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_link_inside_a_fenced_code_block_is_not_checked(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            content = (
                "Example output:\n\n"
                "```\n"
                "See [not a real link](nonexistent-file-in-example-output.md)\n"
                "```\n"
            )
            _write(root / "README.md", content)
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_fragment_only_link_is_not_checked_against_the_filesystem(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "README.md", "Jump to [a section](#some-heading).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class FragmentSuffixTests(unittest.TestCase):
    def test_file_link_with_a_fragment_checks_only_the_file_part(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "01-what-is-snmp.md", "# What is SNMP\n")
            _write(
                root / "README.md",
                "See [intro](docs/01-what-is-snmp.md#versions).\n",
            )
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_missing_file_with_a_fragment_still_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "README.md",
                "See [intro](docs/nope.md#versions).\n",
            )
            result = _run_checker(root)
            self.assertNotEqual(result.returncode, 0)


class GitScopedScanningTests(unittest.TestCase):
    def test_broken_link_in_a_gitignored_file_is_not_scanned(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _run_git(["init", "-q"], cwd=root)
            _write(root / ".gitignore", "scratch/\n")
            _write(root / "scratch" / "notes.md", "See [ghost](nowhere.md).\n")
            _write(root / "README.md", "# Real doc\n")
            _run_git(["add", "-A"], cwd=root)
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_broken_link_in_a_tracked_file_is_still_caught(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _run_git(["init", "-q"], cwd=root)
            _write(root / "README.md", "See [ghost](nowhere.md).\n")
            _run_git(["add", "-A"], cwd=root)
            result = _run_checker(root)
            self.assertNotEqual(result.returncode, 0)


def _run_git(args, cwd: Path) -> None:
    import os

    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    result = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert result.returncode == 0, f"git {' '.join(args)} failed: {result.stdout}{result.stderr}"


class SuccessSummaryTests(unittest.TestCase):
    def test_success_message_reports_a_link_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "target.md", "# Target\n")
            _write(root / "README.md", "See [target](target.md) and [it again](target.md).\n")
            result = _run_checker(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("2", result.stdout)


class RealRepositoryTests(unittest.TestCase):
    """The checker run against this actual, real repository: every relative
    link in every tracked markdown file must resolve. This is the same
    proof-against-reality tests/test_check_oid_citations.py's
    RealCitationTableSysObjectIdTests performs for the citation table."""

    def test_the_real_repository_has_no_broken_relative_links(self):
        repo_root = CHECKER.resolve().parent.parent
        result = _run_checker(repo_root)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
