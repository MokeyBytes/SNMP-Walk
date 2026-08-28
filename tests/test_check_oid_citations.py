"""Tests for the OID citation checker.

The checker's seam is its exit status and stdout, invoked as a subprocess
against a repository root. These tests build small throwaway repository
trees under a temp directory rather than touching the real reference/oids.csv,
so they exercise the checker's behaviour without depending on the size or
content of the real citation table.

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = Path(__file__).resolve().parent / "check_oid_citations.py"

OIDS_CSV_HEADER = (
    "mib_module,object_name,numeric_oid,syntax,indexed_by,meaning,confidence,source_url\n"
)


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)


def _make_repo(tmp_path: Path, oids_rows, extra_files, exceptions_text=""):
    """Build a minimal repo tree: reference/oids.csv, reference/oid-exceptions.txt,
    plus whatever extra files the test wants scanned."""
    _write(
        tmp_path / "reference" / "oids.csv",
        OIDS_CSV_HEADER + "".join(oids_rows),
    )
    _write(tmp_path / "reference" / "oid-exceptions.txt", exceptions_text)
    for rel_path, content in extra_files.items():
        _write(tmp_path / rel_path, content)


def _run_checker(tmp_path: Path):
    return subprocess.run(
        [sys.executable, str(CHECKER), str(tmp_path)],
        capture_output=True,
        text=True,
        timeout=30,
    )


class CheckOidCitationsTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_fabricated_oid_fails_the_build(self):
        """An OID that is not in reference/oids.csv, and not a descendant of
        one that is, must make the checker exit non-zero and name the
        offending file, line and OID in its output."""
        oids_rows = [
            "IF-MIB,ifDescr,1.3.6.1.2.1.2.2.1.2,DisplayString,ifIndex,"
            "interface description,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        fabricated = "1.3.6.1.9.9.9.9.9"  # oid-check: ignore -- this literal is deliberately uncited, used to test the checker itself
        extra_files = {
            "docs/example.md": f"Walk `{fabricated}` to see the fabricated value.\n",
        }
        _make_repo(self.tmp_path, oids_rows, extra_files)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("example.md", combined)
        # a line number must be reported so the offending line is findable
        self.assertTrue(":1:" in combined or "line 1" in combined.lower())

    def test_cited_oid_and_its_instance_descendant_pass(self):
        """An OID exactly matching a cited numeric_oid, and one that is a
        descendant of it (a column OID plus an instance suffix), both
        pass."""
        oids_rows = [
            "IF-MIB,ifOperStatus,1.3.6.1.2.1.2.2.1.8,INTEGER,ifIndex,"
            "operational state,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        extra_files = {
            "docs/example.md": (
                "The column is `1.3.6.1.2.1.2.2.1.8`.\n"
                "Instance 3 on this agent is `1.3.6.1.2.1.2.2.1.8.3`.\n"
            ),
        }
        _make_repo(self.tmp_path, oids_rows, extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_exceptions_file_suppresses_a_listed_oid(self):
        """An OID matching a glob in reference/oid-exceptions.txt is not
        reported, even though it is not in oids.csv, so a document can show
        a deliberately fabricated OID as a teaching counter-example."""
        oids_rows = [
            "IF-MIB,ifDescr,1.3.6.1.2.1.2.2.1.2,DisplayString,ifIndex,"
            "interface description,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        fabricated = "1.3.6.1.9.9.9.9.9"  # oid-check: ignore -- this literal is deliberately uncited, used to test the checker itself
        extra_files = {
            "docs/counter-example.md": f"Do not trust `{fabricated}`, it is invented.\n",
        }
        _make_repo(
            self.tmp_path,
            oids_rows,
            extra_files,
            exceptions_text=f"# deliberately fabricated teaching example\n{fabricated}\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_inline_marker_suppresses_a_finding_on_that_line(self):
        """An `oid-check: ignore` marker on the same line as an uncited OID
        suppresses that specific finding."""
        oids_rows = [
            "IF-MIB,ifDescr,1.3.6.1.2.1.2.2.1.2,DisplayString,ifIndex,"
            "interface description,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        fabricated = "1.3.6.1.9.9.9.9.9"  # oid-check: ignore -- this literal is deliberately uncited, used to test the checker itself
        extra_files = {
            "docs/counter-example.md": (
                f"Do not trust `{fabricated}`.  <!-- oid-check: ignore -->\n"
            ),
        }
        _make_repo(self.tmp_path, oids_rows, extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_checker_reports_a_summary_line_on_success(self):
        """On success the checker prints a one-line summary of how many
        OIDs were checked across how many files."""
        oids_rows = [
            "IF-MIB,ifOperStatus,1.3.6.1.2.1.2.2.1.8,INTEGER,ifIndex,"
            "operational state,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        extra_files = {
            "docs/example.md": "The column is `1.3.6.1.2.1.2.2.1.8`.\n",
        }
        _make_repo(self.tmp_path, oids_rows, extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1", result.stdout)  # one OID, one file

    def test_ignores_the_oids_csv_and_exceptions_file_themselves(self):
        """The checker must not scan reference/oids.csv or
        reference/oid-exceptions.txt as if they were ordinary documentation,
        so a fabricated OID recorded only in the exceptions file for
        explanatory purposes does not itself trip a finding."""
        oids_rows = [
            "IF-MIB,ifOperStatus,1.3.6.1.2.1.2.2.1.8,INTEGER,ifIndex,"
            "operational state,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        fabricated = "1.3.6.1.9.9.9.9.9"  # oid-check: ignore -- this literal is deliberately uncited, used to test the checker itself
        _make_repo(
            self.tmp_path,
            oids_rows,
            extra_files={},
            exceptions_text=f"{fabricated}  # only referenced here, in the exceptions file itself\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_no_oids_in_repo_still_succeeds(self):
        """A repo with no numeric OIDs anywhere outside the citation table
        is a trivial pass, not a failure."""
        oids_rows = [
            "IF-MIB,ifOperStatus,1.3.6.1.2.1.2.2.1.8,INTEGER,ifIndex,"
            "operational state,high,"
            "https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        ]
        extra_files = {
            "docs/example.md": "This document mentions no numbers of note.\n",
        }
        _make_repo(self.tmp_path, oids_rows, extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
