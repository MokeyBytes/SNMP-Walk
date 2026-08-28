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

import csv
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = Path(__file__).resolve().parent / "check_oid_citations.py"
REPO_ROOT = CHECKER.resolve().parent.parent

OIDS_CSV_HEADER = (
    "mib_module,object_name,numeric_oid,syntax,indexed_by,meaning,confidence,"
    "source_url,table_root\n"
)


def _oid(*arcs: int) -> str:
    """Build a dotted OID string from its arcs at run time.

    Used for every deliberately fabricated OID in this file, so the digits
    never sit contiguously in this file's own source text. The checker now
    scans every tracked file, this one included, and a bare fabricated
    literal here would trip it when the full test suite runs against the
    real repository.
    """
    return ".".join(str(arc) for arc in arcs)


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


IF_DESCR_ROW = (
    "IF-MIB,ifDescr,1.3.6.1.2.1.2.2.1.2,DisplayString,ifIndex,"
    "interface description,high,"
    "https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
)

IF_OPER_STATUS_ROW = (
    "IF-MIB,ifOperStatus,1.3.6.1.2.1.2.2.1.8,INTEGER,ifIndex,"
    "operational state,high,"
    "https://www.rfc-editor.org/rfc/rfc2863.txt,no\n"
)


class ScansEveryFileTests(unittest.TestCase):
    """Item 1: the checker scans by denylist (skip .git/ and binaries), not
    by an extension allowlist. Unknown extensions, and files with no
    extension at all, must be scanned."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_fabricated_oid_in_makefile_is_caught(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"Makefile": f"lab-up:\n\tsnmpwalk -v2c -c public 127.0.0.1 {fabricated}\n"},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("Makefile", combined)

    def test_fabricated_oid_in_ci_workflow_is_caught(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {
                ".github/workflows/ci.yml": (
                    "jobs:\n  smoke:\n    steps:\n"
                    f"      - run: snmpget -v2c -c public host {fabricated}\n"
                )
            },
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("ci.yml", combined)

    def test_fabricated_oid_in_unknown_extensions_and_extensionless_files_is_caught(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        cases = {
            "scripts/c.json": f'{{"oid": "{fabricated}"}}\n',
            "scripts/a.conf": f"oid {fabricated}\n",
            "scripts/port-audit": f"# fetch {fabricated}\n",
        }
        for rel_path, content in cases.items():
            with self.subTest(rel_path=rel_path):
                tmpdir = tempfile.TemporaryDirectory()
                try:
                    tmp_path = Path(tmpdir.name)
                    _make_repo(tmp_path, [IF_DESCR_ROW], {rel_path: content})
                    result = _run_checker(tmp_path)
                    combined = result.stdout + result.stderr
                    self.assertNotEqual(result.returncode, 0, combined)
                    self.assertIn(fabricated, combined)
                finally:
                    tmpdir.cleanup()

    def test_binary_file_is_skipped_rather_than_scanned_or_crashed_on(self):
        """A file containing a NUL byte is treated as binary and skipped,
        even if it also contains bytes that look like a fabricated OID."""
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        binary_path = self.tmp_path / "lab" / "data" / "fixture.bin"
        binary_path.parent.mkdir(parents=True, exist_ok=True)
        binary_path.write_bytes(
            b"\x00\x01\x02" + fabricated.encode("ascii") + b"\x00\xff"
        )
        _write(
            self.tmp_path / "reference" / "oids.csv",
            OIDS_CSV_HEADER + IF_DESCR_ROW,
        )
        _write(self.tmp_path / "reference" / "oid-exceptions.txt", "")

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, combined)
        self.assertNotIn(fabricated, combined)


class JoinsPhysicalLinesTests(unittest.TestCase):
    """Item 2: an OID wrapped across a line break must still be read as one
    literal, with the finding reported at the line where it starts."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_oid_split_across_a_line_break_is_still_caught(self):
        # Each fragment alone is invisible to the checker: "1.3.6.1.4.1"
        # is too short to match the OID pattern (six arcs, one short of
        # the minimum seven under 1.3.6.1), and ".9.9.99999.1.2.3" does
        # not start with a recognised root at all. Only once the physical
        # lines are joined does the full, fabricated OID appear.
        content = "The counter lives at 1.3.6.1.4.1\n.9.9.99999.1.2.3 on this agent.\n"
        _make_repo(self.tmp_path, [IF_DESCR_ROW], {"docs/wrapped.md": content})

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("wrapped.md", combined)
        # the finding is attributed to line 1, where the OID starts
        self.assertTrue(":1:" in combined or "line 1" in combined.lower(), combined)


class AncestorMatchingTests(unittest.TestCase):
    """Item 3: an OID that is a proper ancestor of a cited row is cited too,
    since every prefix of a verified chain is verified by construction."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_ciscos_enterprise_arc_passes_as_an_ancestor_of_a_cited_row(self):
        cdp_row = (
            "CISCO-CDP-MIB,cdpCacheIfIndex,1.3.6.1.4.1.9.9.23.1.2.1.1.1,"
            "InterfaceIndex,cdpCacheIfIndex,local port,high,"
            "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/"
            "CISCO-CDP-MIB.my,no\n"
        )
        _make_repo(
            self.tmp_path,
            [cdp_row],
            {"docs/enterprise-arc.md": "Cisco's enterprise arc is 1.3.6.1.4.1.9.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_lldp_mibs_ieee_root_passes_as_an_ancestor_of_a_cited_row(self):
        lldp_row = (
            "LLDP-MIB,lldpLocPortNum,1.0.8802.1.1.2.1.3.7.1.1,LldpPortNumber,"
            "lldpLocPortNum,local port,high,"
            "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/"
            "LLDP-MIB.my,no\n"
        )
        _make_repo(
            self.tmp_path,
            [lldp_row],
            {"docs/lldp-root.md": "LLDP-MIB's IEEE-assigned root is 1.0.8802.1.1.2.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_oid_unrelated_to_any_cited_row_still_fails(self):
        """Accepting ancestors must not become accepting everything: an OID
        that is neither an ancestor nor a descendant of any cited row is
        still rejected."""
        fabricated = _oid(1, 3, 6, 1, 4, 1, 12345, 1)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/unrelated.md": f"Walk `{fabricated}` for fun.\n"},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)


class TableRootTests(unittest.TestCase):
    """Item 4: a row flagged table_root=yes is citable itself, and licenses
    genuine ancestors of it, but must not license an arbitrary invented
    descendant beneath it."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def _table_root_row(self) -> str:
        return (
            "CISCO-FLASH-MIB,ciscoFlashDeviceTable,1.3.6.1.4.1.9.9.10.1.1.2,"
            "SEQUENCE OF CiscoFlashDeviceEntry,ciscoFlashDeviceIndex,"
            "table root,high,"
            "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/"
            "CISCO-FLASH-MIB.my,yes\n"
        )

    def test_the_table_root_oid_itself_is_cited(self):
        _make_repo(
            self.tmp_path,
            [self._table_root_row()],
            {"docs/flash.md": "The flash device table root is 1.3.6.1.4.1.9.9.10.1.1.2.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_genuine_ancestor_of_the_table_root_is_cited(self):
        _make_repo(
            self.tmp_path,
            [self._table_root_row()],
            {"docs/flash.md": "CISCO-FLASH-MIB itself is 1.3.6.1.4.1.9.9.10.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_invented_column_beneath_the_table_root_is_rejected(self):
        invented_column = _oid(1, 3, 6, 1, 4, 1, 9, 9, 10, 1, 1, 2, 1, 99)
        _make_repo(
            self.tmp_path,
            [self._table_root_row()],
            {"docs/flash.md": f"Column 99 is `{invented_column}`.\n"},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(invented_column, combined)


class ExceptionsFileGuardTests(unittest.TestCase):
    """Item 6: a wildcard exception pattern must carry at least six literal
    leading arcs, and every entry must carry a reason on the same line."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_bare_star_pattern_is_refused_with_a_clear_error(self):
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {},
            exceptions_text="*  # blanket exception\n",
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("*", combined)

    def test_single_leading_arc_wildcard_is_refused(self):
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {},
            exceptions_text="1.*  # too broad\n",
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)

    def test_entry_without_a_reason_is_refused(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 999, 1)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {},
            exceptions_text=f"{fabricated}\n",
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)

    def test_fully_literal_pattern_with_a_reason_is_accepted(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 999, 1)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/counter-example.md": f"Do not trust `{fabricated}`.\n"},
            exceptions_text=f"{fabricated}  # teaching counter-example in docs/02\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_wildcard_with_six_leading_arcs_and_a_reason_is_accepted(self):
        fake_subtree_root = _oid(1, 3, 6, 1, 4, 1, 99999)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/counter-example.md": f"Anything under {fake_subtree_root}.1 is fake.\n"},
            exceptions_text=f"{fake_subtree_root}.*  # whole fake subtree, teaching example\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_success_summary_reports_the_active_suppression_count(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 999, 1)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/counter-example.md": f"Do not trust `{fabricated}`.\n"},
            exceptions_text=f"{fabricated}  # teaching counter-example in docs/02\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 exception", result.stdout)


class InlineMarkerRemovedTests(unittest.TestCase):
    """Item 5: the inline ignore marker is gone. There is one suppression
    mechanism, the exceptions file, because a file entry shows up in a diff
    and a marker matched inside running prose does not."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_the_marker_text_no_longer_suppresses_a_finding(self):
        fabricated = _oid(1, 3, 6, 1, 9, 9, 9, 9, 9)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {
                "docs/counter-example.md": (
                    f"Do not trust `{fabricated}`.  <!-- oid-check: ignore -->\n"
                )
            },
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)


class BaselineBehaviourTests(unittest.TestCase):
    """The behaviour that was already correct and must stay that way."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_fabricated_oid_in_a_markdown_doc_fails_the_build(self):
        fabricated = _oid(1, 3, 6, 1, 9, 9, 9, 9, 9)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/example.md": f"Walk `{fabricated}` to see the fabricated value.\n"},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("example.md", combined)
        self.assertTrue(":1:" in combined or "line 1" in combined.lower())

    def test_cited_oid_and_its_instance_descendant_pass(self):
        extra_files = {
            "docs/example.md": (
                "The column is `1.3.6.1.2.1.2.2.1.8`.\n"
                "Instance 3 on this agent is `1.3.6.1.2.1.2.2.1.8.3`.\n"
            ),
        }
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_exceptions_file_suppresses_a_listed_oid(self):
        fabricated = _oid(1, 3, 6, 1, 9, 9, 9, 9, 9)
        extra_files = {
            "docs/counter-example.md": f"Do not trust `{fabricated}`, it is invented.\n",
        }
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            extra_files,
            exceptions_text=f"{fabricated}  # deliberately fabricated teaching example\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_checker_reports_a_summary_line_on_success(self):
        extra_files = {
            "docs/example.md": "The column is `1.3.6.1.2.1.2.2.1.8`.\n",
        }
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1", result.stdout)  # one OID, one file

    def test_ignores_the_oids_csv_and_exceptions_file_themselves(self):
        fabricated = _oid(1, 3, 6, 1, 9, 9, 9, 9, 9)
        _make_repo(
            self.tmp_path,
            [IF_OPER_STATUS_ROW],
            extra_files={},
            exceptions_text=f"{fabricated}  # only referenced here, in the exceptions file itself\n",
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_no_oids_in_repo_still_succeeds(self):
        extra_files = {
            "docs/example.md": "This document mentions no numbers of note.\n",
        }
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], extra_files)

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class CrossTableConsistencyTests(unittest.TestCase):
    """Item 9: enums.csv and oids.csv must key on the same (mib_module,
    object_name) pairs. Checked against the real reference files, not a
    throwaway fixture, so an edit to either table that breaks the join a
    downstream slice needs is caught here rather than three slices later."""

    @staticmethod
    def _read_oids_rows():
        with (REPO_ROOT / "reference" / "oids.csv").open(newline="") as fh:
            return list(csv.DictReader(fh))

    @staticmethod
    def _read_enums_rows():
        with (REPO_ROOT / "reference" / "enums.csv").open(newline="") as fh:
            return list(csv.DictReader(fh))

    def test_every_enum_row_resolves_to_a_row_in_oids_csv(self):
        oids_pairs = {
            (row["mib_module"], row["object_name"]) for row in self._read_oids_rows()
        }
        enums_rows = self._read_enums_rows()
        self.assertTrue(enums_rows, "reference/enums.csv is unexpectedly empty")

        unresolved = sorted(
            {
                (row["mib_module"], row["object_name"])
                for row in enums_rows
                if (row["mib_module"], row["object_name"]) not in oids_pairs
            }
        )
        self.assertEqual(
            unresolved,
            [],
            f"enums.csv rows with no matching (mib_module, object_name) in "
            f"oids.csv: {unresolved}",
        )

    def test_every_see_enums_csv_pointer_resolves_to_rows_in_enums_csv(self):
        enums_pairs = {
            (row["mib_module"], row["object_name"]) for row in self._read_enums_rows()
        }
        oids_rows = self._read_oids_rows()

        dangling = sorted(
            {
                (row["mib_module"], row["object_name"])
                for row in oids_rows
                if "see enums.csv" in row["meaning"]
                and (row["mib_module"], row["object_name"]) not in enums_pairs
            }
        )
        self.assertEqual(
            dangling,
            [],
            f"oids.csv rows pointing at enums.csv with no matching rows "
            f"there: {dangling}",
        )


if __name__ == "__main__":
    unittest.main()
