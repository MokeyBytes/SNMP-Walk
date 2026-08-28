"""Tests for the reference table structural checker.

The checker's seam is its exit status and stdout/stderr, invoked as a
subprocess against a repository root, matching tests/test_check_oid_citations.py
and tests/test_check_links.py. These tests build small throwaway
repository trees under a temp directory rather than touching the real
reference/oids.csv or reference/enums.csv, so they exercise the checker's
behaviour without depending on the size or content of the real tables.
One test (RealRepositoryTests) runs the checker against this actual
repository, which is the regression guard for decision 100's defect: it
is the test that was watched red against the real, still-broken
reference/oids.csv before that row was fixed.

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = Path(__file__).resolve().parent / "check_reference_tables.py"
REPO_ROOT = CHECKER.resolve().parent.parent

OIDS_HEADER = (
    "mib_module,object_name,numeric_oid,syntax,indexed_by,meaning,"
    "confidence,source_url,table_root\n"
)
ENUMS_HEADER = "mib_module,object_name,value,label,source_url\n"

GOOD_OID_ROW = (
    'IF-MIB,ifStackLowerLayer,1.3.6.1.2.1.31.1.2.1.2,InterfaceIndexOrZero,'
    '"ifStackHigherLayer,ifStackLowerLayer",'
    '"ifIndex of the sub-layer running beneath the one identified by '
    'ifStackHigherLayer in the same row, or zero if there is none; '
    'not-accessible, forms part of the index",'
    "high,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
)

# The line 178 shape verbatim: an unquoted comma inside meaning shifts
# every column after it by one.
BROKEN_STACK_STATUS_ROW = (
    "IF-MIB,ifStackStatus,1.3.6.1.2.1.31.1.2.1.3,RowStatus,"
    '"ifStackHigherLayer,ifStackLowerLayer",'
    "RowStatus of the stacking relationship between the two rows; "
    "read-create, unlike its two not-accessible index columns,"
    "high,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
)

FIXED_STACK_STATUS_ROW = (
    "IF-MIB,ifStackStatus,1.3.6.1.2.1.31.1.2.1.3,RowStatus,"
    '"ifStackHigherLayer,ifStackLowerLayer",'
    '"RowStatus of the stacking relationship between the two rows; '
    'read-create, unlike its two not-accessible index columns",'
    "high,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
)

GOOD_ENUM_ROW = (
    "IF-MIB,ifAdminStatus,1,up,https://www.rfc-editor.org/rfc/rfc2863.txt\n"
)


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _git_env() -> dict:
    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    return env


def _init_git_repo_and_commit_all(tmp_path: Path) -> None:
    env = _git_env()
    subprocess.run(["git", "init", "-q"], cwd=tmp_path, env=env, check=True)
    subprocess.run(["git", "add", "-A"], cwd=tmp_path, env=env, check=True)
    subprocess.run(
        [
            "git",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "user.name=Test",
            "commit",
            "-q",
            "-m",
            "init",
        ],
        cwd=tmp_path,
        env=env,
        check=True,
    )


def _make_repo(
    tmp_path: Path,
    oids_rows: list[str] | None = None,
    enums_rows: list[str] | None = None,
    write_oids: bool = True,
    write_enums: bool = True,
) -> None:
    if write_oids:
        _write(
            tmp_path / "reference" / "oids.csv",
            OIDS_HEADER + "".join(oids_rows or [GOOD_OID_ROW]),
        )
    if write_enums:
        _write(
            tmp_path / "reference" / "enums.csv",
            ENUMS_HEADER + "".join(enums_rows or [GOOD_ENUM_ROW]),
        )
    _init_git_repo_and_commit_all(tmp_path)


def _run_checker(tmp_path: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(CHECKER), str(tmp_path)],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )


class FieldCountTests(unittest.TestCase):
    """The defect decision 100 records: an unquoted comma inside a quoted
    CSV field, parsed with a real parser, produces a row with more fields
    than the header declares. That is exactly what this checker exists to
    catch."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_an_unquoted_comma_that_shifts_every_later_column_is_caught(self):
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, BROKEN_STACK_STATUS_ROW])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("oids.csv:3", combined)
        self.assertIn("10 field(s)", combined)
        self.assertIn("header declares 9", combined)

    def test_the_same_row_correctly_quoted_passes(self):
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, FIXED_STACK_STATUS_ROW])

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_short_row_is_caught_too(self):
        short_row = "IF-MIB,ifStackStatus,1.3.6.1.2.1.31.1.2.1.3,RowStatus\n"
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, short_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("4 field(s)", combined)


class ConfidenceDomainTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_confidence_value_this_project_never_uses_is_caught(self):
        bad_row = (
            "IF-MIB,ifSpeed,1.3.6.1.2.1.2.2.1.5,Gauge32,ifIndex,"
            "reported speed in bits per second,"
            "maybe,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
        )
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("confidence", combined)
        self.assertIn("'maybe'", combined)


class TableRootDomainTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_table_root_value_outside_yes_no_is_caught(self):
        bad_row = (
            "IF-MIB,ifSpeed,1.3.6.1.2.1.2.2.1.5,Gauge32,ifIndex,"
            "reported speed in bits per second,"
            "high,https://www.rfc-editor.org/rfc/rfc2863.txt,maybe\n"
        )
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("table_root", combined)


class SourceUrlTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_source_url_that_is_not_a_url_is_caught_in_oids_csv(self):
        bad_row = (
            "IF-MIB,ifSpeed,1.3.6.1.2.1.2.2.1.5,Gauge32,ifIndex,"
            "reported speed in bits per second,"
            "high,high,no\n"
        )
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("source_url", combined)

    def test_a_source_url_that_is_not_a_url_is_caught_in_enums_csv(self):
        bad_row = "IF-MIB,ifAdminStatus,2,down,not-a-url\n"
        _make_repo(self.tmp_path, enums_rows=[GOOD_ENUM_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("enums.csv:3", combined)
        self.assertIn("source_url", combined)


class NumericOidTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_non_numeric_oid_is_caught(self):
        bad_row = (
            "IF-MIB,ifSpeed,not-an-oid,Gauge32,ifIndex,"
            "reported speed in bits per second,"
            "high,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
        )
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("numeric_oid", combined)

    def test_a_leading_zero_arc_is_caught(self):
        # Built at run time, not as a bare literal: tests/check_oid_citations.py
        # scans every tracked file including this one, and a leading-zero
        # arc is never treated as cited even when its unpadded form is
        # (its own _has_leading_zero_arc guard), so a literal digit run
        # here would trip that checker over its own test fixture.
        leading_zero_oid = "1.3.6.1.2.1.2.2.1." + "05"
        bad_row = (
            f"IF-MIB,ifSpeed,{leading_zero_oid},Gauge32,ifIndex,"
            "reported speed in bits per second,"
            "high,https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
        )
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, bad_row])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("numeric_oid", combined)


class DuplicateKeyTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_duplicate_mib_module_object_name_pair_in_oids_csv_is_caught(self):
        _make_repo(self.tmp_path, oids_rows=[GOOD_OID_ROW, GOOD_OID_ROW])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("duplicate", combined)

    def test_enums_csv_legitimately_repeats_mib_module_object_name(self):
        """enums.csv has one row per label an object can take, so the same
        (mib_module, object_name) pair repeating with a different value is
        not a defect."""
        row_up = "IF-MIB,ifAdminStatus,1,up,https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        row_down = "IF-MIB,ifAdminStatus,2,down,https://www.rfc-editor.org/rfc/rfc2863.txt\n"
        _make_repo(self.tmp_path, enums_rows=[row_up, row_down])

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_duplicate_mib_module_object_name_value_triple_in_enums_csv_is_caught(self):
        _make_repo(self.tmp_path, enums_rows=[GOOD_ENUM_ROW, GOOD_ENUM_ROW])

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("duplicate", combined)


class HeaderTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_a_renamed_column_is_caught(self):
        header = OIDS_HEADER.replace("confidence", "confidence_level")
        _write(self.tmp_path / "reference" / "oids.csv", header + GOOD_OID_ROW)
        _write(
            self.tmp_path / "reference" / "enums.csv",
            ENUMS_HEADER + GOOD_ENUM_ROW,
        )
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("header does not match", combined)


class ExaminesNothingFailsTests(unittest.TestCase):
    """A check that reports success having examined nothing has failed,
    not passed (CONTEXT.md's definition of "check", decision 96)."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_neither_reference_file_present_fails_rather_than_passing(self):
        _write(self.tmp_path / "README.md", "nothing to see here\n")
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("no reference table file(s) found", combined)

    def test_a_reference_file_with_a_header_but_no_data_rows_fails(self):
        _write(self.tmp_path / "reference" / "oids.csv", OIDS_HEADER)
        _write(self.tmp_path / "reference" / "enums.csv", ENUMS_HEADER + GOOD_ENUM_ROW)
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("no data rows", combined)

    def test_a_gitignored_reference_file_is_treated_as_missing_not_skipped(self):
        _write(self.tmp_path / "reference" / "oids.csv", OIDS_HEADER + GOOD_OID_ROW)
        _write(self.tmp_path / "reference" / "enums.csv", ENUMS_HEADER + GOOD_ENUM_ROW)
        _write(self.tmp_path / ".gitignore", "reference/oids.csv\n")
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("reference/oids.csv: not found in scope", combined)


class CleanRunTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_two_well_formed_files_pass_and_summary_names_row_count(self):
        _make_repo(self.tmp_path)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("2 file(s)", result.stdout)
        self.assertIn("2 data row(s)", result.stdout)


class RealRepositoryTests(unittest.TestCase):
    """Run against the actual repository's reference/oids.csv and
    reference/enums.csv, not a throwaway fixture. This is the test that
    was watched red against decision 100's real, still-broken line 178
    before that row was fixed, and it stays here as the regression guard:
    a return of the same defect, or a new one shaped like it, fails this
    test against the tree a contributor is actually looking at."""

    def test_real_reference_tables_pass_structurally(self):
        result = _run_checker(REPO_ROOT)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
