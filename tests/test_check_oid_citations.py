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
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests._scan_scope import GIT_MODE_DESCRIPTION, WALK_MODE_DESCRIPTION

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


def _oid_str(*arcs: str) -> str:
    """Like _oid, but each arc is already a string.

    Needed for a malformed arc such as '02': Python has no integer literal
    for a leading zero, so the arcs must be passed as strings instead of
    built from ints.
    """
    return ".".join(arcs)


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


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
        check=False,
    )


def _git_env() -> dict:
    """An environment for driving throwaway git fixtures that is isolated
    from the developer's own global/system git config, so these tests do
    not depend on a host identity being configured."""
    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    return env


def _run_git(args, cwd: Path, env: dict) -> subprocess.CompletedProcess:
    result = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert result.returncode == 0, (
        f"git {' '.join(args)} failed in {cwd}: {result.stdout}{result.stderr}"
    )
    return result


def _init_git_repo_and_commit_all(tmp_path: Path) -> dict:
    """git init the given directory and commit everything currently on
    disk there, using a pinned identity so the test does not depend on the
    host's git config. Returns the isolated env used, for any follow-up
    git calls the test wants to make."""
    env = _git_env()
    _run_git(["init", "-q"], tmp_path, env)
    _run_git(["add", "-A"], tmp_path, env)
    _run_git(
        [
            "-c",
            "user.email=builder@example.com",
            "-c",
            "user.name=Builder",
            "commit",
            "-q",
            "-m",
            "fixture",
        ],
        tmp_path,
        env,
    )
    return env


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

SYS_DESCR_ROW = (
    "SNMPv2-MIB,sysDescr,1.3.6.1.2.1.1.1,DisplayString,(scalar),"
    "system description,high,"
    "https://www.rfc-editor.org/rfc/rfc3418.txt,no\n"
)

SYS_UPTIME_ROW = (
    "SNMPv2-MIB,sysUpTime,1.3.6.1.2.1.1.3,TimeTicks,(scalar),"
    "time since last reinit,high,"
    "https://www.rfc-editor.org/rfc/rfc3418.txt,no\n"
)

FLASH_DEVICE_TABLE_ROOT_ROW = (
    "CISCO-FLASH-MIB,ciscoFlashDeviceTable,1.3.6.1.4.1.9.9.10.1.1.2,"
    "SEQUENCE OF CiscoFlashDeviceEntry,ciscoFlashDeviceIndex,"
    "table root,high,"
    # Kept whole on one physical line rather than split at the '/' before
    # the filename: a checker that scans per line (this file's own
    # subject, and tests/check_external_urls.py besides) sees a split
    # here as a real, truncated citation URL rather than test fixture
    # text, which is exactly the false positive tests/check_external_urls.py
    # produced against this file before that checker excluded its own
    # test fixtures from the real URLs it reports.
    "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/CISCO-FLASH-MIB.my"
    ",yes\n"
)


class ScansEveryFileTests(unittest.TestCase):
    """The checker scans by denylist (skip .git/ and binaries), not by an
    extension allowlist. Unknown extensions, and files with no extension at
    all, must be scanned."""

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


class GenuineLineSplitTests(unittest.TestCase):
    """A line ending mid-OID, whose successor begins with '.' and a digit,
    is the one genuine physical-line split this checker reassembles. This
    replaces the old whole-file join: it fires only on this exact pattern,
    never on the rest of the file."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_oid_split_across_a_line_break_is_still_caught(self):
        # Each fragment alone is invisible to the checker: "1.3.6.1.4.1"
        # is too short to match the OID pattern (six arcs, one short of
        # the minimum seven under 1.3.6.1), and ".9.9.99999.1.2.3" does
        # not start with a recognised root at all. Only the narrow split
        # detector, which fires because line 2 starts with '.' and a
        # digit, reassembles the two into one literal.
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

    def test_cited_instance_split_across_a_line_break_still_passes(self):
        """The split detector checks the reassembled OID against the
        citation table like any other match: a legitimate wrapped OID
        must still pass, not merely fail loudly."""
        content = "ifOperStatus for this port is 1.3.6.1.2.1.2.2.1.8\n.3 on this agent.\n"
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], {"docs/wrapped-ok.md": content})

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class NoFabricationAcrossAdjacentLinesTests(unittest.TestCase):
    """Round 2's regression: two innocent, unrelated OIDs sitting on
    adjacent lines must never be merged into a finding that names an OID
    that does not appear anywhere in the file."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_two_cited_oids_on_adjacent_lines_produce_no_finding(self):
        content = (
            "1.3.6.1.2.1.1.3.0|67|123456789\n"
            "1.3.6.1.2.1.2.2.1.2.1|4|GigabitEthernet1/0/1\n"
        )
        _make_repo(
            self.tmp_path,
            [SYS_UPTIME_ROW, IF_DESCR_ROW],
            {"lab/data/adjacent.snmprec": content},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, combined)
        self.assertNotIn("uncited OID", combined)


class SixLineSnmprecFixtureTests(unittest.TestCase):
    """The realistic case the round-2 review broke: a six-line .snmprec
    fixture in the real OID|type|value shape, with a fabricated OID in the
    middle. All six OIDs must be checked, and the fabricated one, and only
    the fabricated one, must be reported, with the reported string matching
    the OID exactly as written in the file."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_fabricated_oid_on_line_five_of_six_is_the_only_finding(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 1, 24941, 3, 6, 1, 2, 1, 1, 3, 0)
        content = (
            "1.3.6.1.2.1.1.1.0|4|Cisco IOS Software, C9300L Software, Version 17.9.4a\n"
            "1.3.6.1.2.1.1.3.0|67|123456789\n"
            "1.3.6.1.2.1.2.2.1.2.1|4|GigabitEthernet1/0/1\n"
            "1.3.6.1.2.1.2.2.1.8.1|2|1\n"
            f"{fabricated}|4|not in the citation table\n"
            "1.3.6.1.2.1.2.2.1.2.2|4|GigabitEthernet1/0/2\n"
        )
        _make_repo(
            self.tmp_path,
            [SYS_DESCR_ROW, SYS_UPTIME_ROW, IF_DESCR_ROW, IF_OPER_STATUS_ROW],
            {"lab/data/c9300-stack.snmprec": content},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        finding_lines = [
            line for line in combined.splitlines() if ": uncited OID " in line
        ]
        self.assertEqual(len(finding_lines), 1, combined)
        self.assertIn(fabricated, finding_lines[0])
        self.assertIn(":5:", finding_lines[0])


class SwallowAndTruncateTests(unittest.TestCase):
    """Two more symptoms of the same round-2 defect: an OID at the very
    start of a line, right after a word-ending predecessor line, must not
    be swallowed; an OID at the very end of a line, right before a
    word-starting successor line, must not be truncated to a shorter,
    cited ancestor."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_oid_at_start_of_line_after_a_word_ending_line_is_not_swallowed(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        content = f"Then walk\n{fabricated}\n"
        _make_repo(self.tmp_path, [IF_DESCR_ROW], {"docs/steps.md": content})

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)

    def test_oid_at_end_of_line_before_a_word_starting_line_is_not_truncated(self):
        # Arc 99 below is not a descendant of the cited ifOperStatus
        # column, which ends in arc 8: the last arc differs. A truncation
        # to the shared ancestor (ifEntry) would wrongly pass; the full,
        # uncited literal must be reported.
        uncited = _oid(1, 3, 6, 1, 2, 1, 2, 2, 1, 99)
        content = f"Walk {uncited}\nreturns the widget index.\n"
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], {"docs/steps.md": content})

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(uncited, combined)


class EncodingTests(unittest.TestCase):
    """A file this checker cannot decode as UTF-8 must fail the run and
    name the file, never pass over it in silence."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_latin1_file_fails_the_run_and_names_the_file(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        _write(
            self.tmp_path / "reference" / "oids.csv",
            OIDS_CSV_HEADER + IF_DESCR_ROW,
        )
        _write(self.tmp_path / "reference" / "oid-exceptions.txt", "")
        latin1_path = self.tmp_path / "docs" / "latin1.md"
        latin1_path.parent.mkdir(parents=True, exist_ok=True)
        latin1_path.write_bytes(
            f"Caf\xe9 reading: {fabricated} is fabricated.\n".encode("latin-1")
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("latin1.md", combined)


class MalformedOidTests(unittest.TestCase):
    """int() parsing collapses leading zeros, so a copy-paste artefact like
    an arc written '02' must not launder into the cited OID '2'."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_leading_zero_arc_is_rejected_rather_than_laundered(self):
        malformed = _oid_str("1", "3", "6", "1", "2", "1", "02", "2", "1", "8")
        content = f"Column is `{malformed}`.\n"
        _make_repo(self.tmp_path, [IF_OPER_STATUS_ROW], {"docs/malformed.md": content})

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(malformed, combined)

    def test_bare_zero_arc_is_not_treated_as_a_leading_zero(self):
        """A trailing instance arc of exactly '0' (e.g. a scalar's .0) is
        not a leading-zero defect and must keep passing."""
        content = "The scalar instance is `1.3.6.1.2.1.1.1.0`.\n"
        _make_repo(self.tmp_path, [SYS_DESCR_ROW], {"docs/scalar.md": content})

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class SymlinkedDirectoryTests(unittest.TestCase):
    """rglob does not descend into a symlinked directory, which is the
    right call, but the resulting unscanned subtree must be named in the
    summary rather than passed over in silence."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_symlinked_directory_is_named_in_the_summary(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        outside = self.tmp_path.parent / f"{self.tmp_path.name}-outside"
        outside.mkdir()
        self.addCleanup(lambda: __import__("shutil").rmtree(outside, ignore_errors=True))
        _write(outside / "hidden.md", f"Never scanned: {fabricated}\n")

        _make_repo(self.tmp_path, [IF_DESCR_ROW], {})
        (self.tmp_path / "docs").mkdir(exist_ok=True)
        (self.tmp_path / "docs" / "linked").symlink_to(outside, target_is_directory=True)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, combined)
        self.assertNotIn(fabricated, combined)
        self.assertIn("linked", combined)


class AncestorMatchingTests(unittest.TestCase):
    """An OID that is a proper ancestor of a cited row is cited too, since
    every prefix of a verified chain is verified by construction."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_ciscos_enterprise_arc_passes_as_an_ancestor_of_a_cited_row(self):
        cdp_row = (
            "CISCO-CDP-MIB,cdpCacheIfIndex,1.3.6.1.4.1.9.9.23.1.2.1.1.1,"
            "InterfaceIndex,cdpCacheIfIndex,local port,high,"
            # Kept whole on one line: split at the '/' before the
            # filename, this reads as a real, truncated citation URL to
            # a checker that scans per line (tests/check_external_urls.py).
            "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/CISCO-CDP-MIB.my,no\n"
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
            # Kept whole on one line; see the CDP row above for why.
            "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/LLDP-MIB.my,no\n"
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
    """A row flagged table_root=yes is citable itself, and licenses genuine
    ancestors of it, but must not license an arbitrary invented descendant
    beneath it."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_the_table_root_oid_itself_is_cited(self):
        _make_repo(
            self.tmp_path,
            [FLASH_DEVICE_TABLE_ROOT_ROW],
            {"docs/flash.md": "The flash device table root is 1.3.6.1.4.1.9.9.10.1.1.2.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_genuine_ancestor_of_the_table_root_is_cited(self):
        _make_repo(
            self.tmp_path,
            [FLASH_DEVICE_TABLE_ROOT_ROW],
            {"docs/flash.md": "CISCO-FLASH-MIB itself is 1.3.6.1.4.1.9.9.10.\n"},
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_invented_column_beneath_the_table_root_is_rejected(self):
        invented_column = _oid(1, 3, 6, 1, 4, 1, 9, 9, 10, 1, 1, 2, 1, 99)
        _make_repo(
            self.tmp_path,
            [FLASH_DEVICE_TABLE_ROOT_ROW],
            {"docs/flash.md": f"Column 99 is `{invented_column}`.\n"},
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(invented_column, combined)


class ExceptionsFileGuardTests(unittest.TestCase):
    """A wildcard exception pattern's literal prefix must be a descendant
    of a row already in the citation table, so a suppression can only ever
    narrow something already cited, never license a whole vendor or
    standard branch. Every entry must also carry a reason on the same
    line."""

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

    def test_enterprises_wildcard_is_refused(self):
        """1.3.6.1.4.1.* would license the entire vendor enterprise arc; it
        narrows nothing already cited and must be refused."""
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {},
            exceptions_text="1.3.6.1.4.1.*  # too broad\n",
        )

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn("descendant", combined.lower())

    def test_mib2_wildcard_is_refused(self):
        """1.3.6.1.2.1.* would license the entire standard management
        branch; it narrows nothing already cited and must be refused."""
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {},
            exceptions_text="1.3.6.1.2.1.*  # too broad\n",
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

    def test_wildcard_narrowing_a_cited_table_root_is_accepted(self):
        """A wildcard whose literal prefix descends from an already-cited
        row, here the flash device table root, is a legitimate narrowing
        and must be accepted."""
        invented_column_root = _oid(1, 3, 6, 1, 4, 1, 9, 9, 10, 1, 1, 2, 1)
        invented_column = f"{invented_column_root}.99"
        _make_repo(
            self.tmp_path,
            [FLASH_DEVICE_TABLE_ROOT_ROW],
            {"docs/counter-example.md": f"Column 99, `{invented_column}`, is invented.\n"},
            exceptions_text=(
                f"{invented_column_root}.*  "
                "# invented column 99, teaching counter-example\n"
            ),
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
    """The inline ignore marker is gone. There is one suppression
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
        # "1 OID(s) checked", not a bare "1": "across 1 file(s)" also
        # contributes a lone "1" to this line, so a bare-digit assertion
        # here would still pass even if the OID count itself were wrong.
        self.assertIn("1 OID(s) checked", result.stdout)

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


class RealCitationTableSysObjectIdTests(unittest.TestCase):
    """Round 4's regression case, checked against the real reference/oids.csv
    rather than a throwaway fixture: sysObjectID values are themselves OIDs,
    so an .snmprec-style fixture line that prints a real Catalyst 9300
    sysObjectID value must pass the checker. This is exactly the case that
    failed and is the reason this round exists: the checker correctly
    refused a fixture holding one of these values before the product
    identifiers were added to the citation table."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def _make_repo_with_real_oids_csv(self, extra_files):
        real_oids_csv = (REPO_ROOT / "reference" / "oids.csv").read_text(
            encoding="utf-8"
        )
        _write(self.tmp_path / "reference" / "oids.csv", real_oids_csv)
        _write(self.tmp_path / "reference" / "oid-exceptions.txt", "")
        for rel_path, content in extra_files.items():
            _write(self.tmp_path / rel_path, content)

    def test_c9300_fixed_stack_sysobjectid_value_in_snmprec_fixture_passes(self):
        content = (
            "1.3.6.1.2.1.1.1.0|4|Cisco IOS Software, C9300 Software\n"
            "1.3.6.1.2.1.1.2.0|6|1.3.6.1.4.1.9.1.2494\n"
        )
        self._make_repo_with_real_oids_csv(
            {"lab/data/c9300-stack.snmprec": content}
        )

        result = _run_checker(self.tmp_path)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class CrossTableConsistencyTests(unittest.TestCase):
    """enums.csv and oids.csv must key on the same (mib_module,
    object_name) pairs, and every enum row must carry its own citation.
    Checked against the real reference files, not a throwaway fixture, so
    an edit to either table that breaks a join or drops a citation is
    caught here rather than three slices later."""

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

    def test_every_enum_row_has_a_non_empty_source_url(self):
        blank = [
            (row["mib_module"], row["object_name"], row["value"])
            for row in self._read_enums_rows()
            if not (row.get("source_url") or "").strip()
        ]
        self.assertEqual(
            blank,
            [],
            f"enums.csv rows with an empty source_url: {blank}",
        )


class GitScopedScanningTests(unittest.TestCase):
    """The checker must scan only what the repository actually tracks: a
    gitignored directory is process scratch, not reader-facing content, and
    a fabricated OID inside one is not a defect. Decision 38."""

    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmpdir.name)

    def tearDown(self):
        self._tmpdir.cleanup()

    def test_fabricated_oid_in_a_gitignored_directory_is_not_scanned(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 99999, 1, 2, 3)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {
                ".gitignore": "scratch/\n",
                "scratch/review-notes.md": f"Deliberately wrong: {fabricated}\n",
            },
        )
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, combined)
        self.assertNotIn(fabricated, combined)

    def test_fabricated_oid_in_a_non_ignored_file_in_the_same_repo_is_still_caught(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 88888, 4, 5, 6)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {
                ".gitignore": "scratch/\n",
                "scratch/review-notes.md": "Ignored scratch, no OIDs of note here.\n",
                "docs/example.md": f"Walk `{fabricated}` to see the fabricated value.\n",
            },
        )
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("example.md", combined)

    def test_non_git_directory_still_falls_back_to_the_full_walk(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 77777, 7, 8, 9)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {"docs/example.md": f"Walk `{fabricated}` to see the fabricated value.\n"},
        )
        # Deliberately no git init: this directory is not a work tree.

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)

    def test_tracked_file_whose_path_contains_a_space_is_scanned(self):
        fabricated = _oid(1, 3, 6, 1, 4, 1, 9, 9, 66666, 1, 1, 1)
        _make_repo(
            self.tmp_path,
            [IF_DESCR_ROW],
            {
                "lab data/wrapped notes.md": (
                    f"Walk `{fabricated}` to see the fabricated value.\n"
                ),
            },
        )
        _init_git_repo_and_commit_all(self.tmp_path)

        result = _run_checker(self.tmp_path)

        combined = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, combined)
        self.assertIn(fabricated, combined)
        self.assertIn("wrapped notes.md", combined)

    def test_success_summary_names_the_scan_mode(self):
        _make_repo(self.tmp_path, [IF_DESCR_ROW], {"docs/example.md": "No OIDs here.\n"})
        _init_git_repo_and_commit_all(self.tmp_path)

        git_result = _run_checker(self.tmp_path)
        self.assertEqual(git_result.returncode, 0, git_result.stdout + git_result.stderr)
        # Pinned to the exact wording tests/_scan_scope.py owns, not a
        # bare "git" substring: WALK_MODE_DESCRIPTION also contains the
        # word "git" ("not a git work tree"), so a mutation that deleted
        # git mode outright and always fell back to the walk would still
        # satisfy a substring check here.
        self.assertIn(GIT_MODE_DESCRIPTION, git_result.stdout)

        with tempfile.TemporaryDirectory() as other:
            other_path = Path(other)
            _make_repo(other_path, [IF_DESCR_ROW], {"docs/example.md": "No OIDs here.\n"})
            walk_result = _run_checker(other_path)
            self.assertEqual(
                walk_result.returncode, 0, walk_result.stdout + walk_result.stderr
            )
            self.assertIn(WALK_MODE_DESCRIPTION, walk_result.stdout)


if __name__ == "__main__":
    unittest.main()
