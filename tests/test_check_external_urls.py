"""Tests for tests/check_external_urls.py, the opt-in external-URL checker
(decision 85).

Hermetic by construction: every test that would otherwise touch the
network instead injects a fake `fetch` function into classify_url()/
check(), matching the seam check_external_urls.py itself defines
(FetchFn). No test in this file makes a real request; CI never runs this
checker at all, and this suite exists to prove its parsing and reporting
logic without needing network access to do it.

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests.check_external_urls import check, classify_url, find_external_urls


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


class UrlExtractionTests(unittest.TestCase):
    def test_finds_a_url_in_a_markdown_link(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "README.md",
                "See [the RFC](https://www.rfc-editor.org/rfc/rfc3418.txt) for details.\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn("https://www.rfc-editor.org/rfc/rfc3418.txt", first_seen)

    def test_finds_a_url_in_a_csv_column_not_just_markdown(self):
        # This is the concrete case decision 85 is about: oids.csv's own
        # source_url column, a bare CSV field with no markdown syntax
        # around it at all.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "reference" / "oids.csv",
                "mib_module,object_name,source_url\n"
                "IF-MIB,ifDescr,https://raw.githubusercontent.com/example/MIB.my\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn(
                "https://raw.githubusercontent.com/example/MIB.my", first_seen
            )

    def test_a_url_immediately_followed_by_a_csv_column_is_not_swallowed(self):
        # The real bug this guards: reference/oids.csv's source_url
        # column is immediately followed by ",no" or ",yes" (the
        # table_root column) with no space, e.g. "...rfc3418.txt,no". A
        # URL pattern that treats ',' as a valid URL character would
        # report a URL that does not actually exist anywhere: the real
        # one, plus a fabricated trailing ",no".
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "reference" / "oids.csv",
                "mib_module,object_name,source_url,table_root\n"
                "SNMPv2-MIB,sysDescr,https://www.rfc-editor.org/rfc/rfc3418.txt,no\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn("https://www.rfc-editor.org/rfc/rfc3418.txt", first_seen)
            self.assertNotIn(
                "https://www.rfc-editor.org/rfc/rfc3418.txt,no", first_seen
            )

    def test_trailing_sentence_punctuation_is_stripped(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "note.md", "See https://example.invalid/page.\n")
            _, first_seen = find_external_urls(root)
            self.assertIn("https://example.invalid/page", first_seen)
            self.assertNotIn("https://example.invalid/page.", first_seen)

    def test_a_url_in_a_markdown_paren_is_not_truncated_early(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "README.md",
                "[link](https://example.invalid/a/b/c)\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn("https://example.invalid/a/b/c", first_seen)

    def test_the_same_url_repeated_is_reported_once_at_its_first_location(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "a.md",
                "First mention: https://example.invalid/shared\n",
            )
            _write(
                root / "docs" / "b.md",
                "Second mention: https://example.invalid/shared\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertEqual(
                sum(1 for u in first_seen if u == "https://example.invalid/shared"), 1
            )

    def test_a_url_embedded_in_a_shell_default_value_expansion_is_recovered_cleanly(self):
        # mibs/fetch-mibs.sh's real shape: the default URL sits directly
        # inside `${VAR:-URL}`, so the closing brace must not be swept in
        # as though it were part of the path.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "mibs" / "fetch-mibs.sh",
                'BASE_URL="${CISCO_MIB_BASE_URL:-https://raw.githubusercontent.com/'
                'cisco/cisco-mibs/main/v2}"\n',
            )
            _, first_seen = find_external_urls(root)
            self.assertIn(
                "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2",
                first_seen,
            )
            self.assertNotIn(
                "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2}",
                first_seen,
            )

    def test_relative_links_and_mailto_are_not_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "README.md",
                "See [lessons](docs/01-intro.md) or [us](mailto:nobody@example.invalid).\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertEqual(first_seen, {})

    def test_this_checkers_own_source_file_is_excluded_from_scanning(self):
        # check_external_urls.py's own docstring uses illustrative
        # example.invalid URLs (RFC 2606's reserved, never-resolves
        # domain) to explain the punctuation-stripping rule. Scanning the
        # real, installed copy of this script must not attribute any URL
        # to its own source file.
        repo_root = Path(__file__).resolve().parent.parent
        checker_path = repo_root / "tests" / "check_external_urls.py"
        _, first_seen = find_external_urls(repo_root)
        for url, (path, _lineno) in first_seen.items():
            self.assertNotEqual(
                path, checker_path, f"{url} was attributed to its own checker source"
            )


class ClassifyUrlTests(unittest.TestCase):
    """classify_url() against an injected fake fetch: no network access."""

    def test_a_200_on_head_is_reachable(self):
        def fake_fetch(url, method, timeout):
            self.assertEqual(method, "HEAD")
            return 200, url, None

        status, detail = classify_url("https://example.invalid/ok", fake_fetch)
        self.assertEqual(status, "reachable")
        self.assertIn("200", detail)

    def test_a_405_on_head_retries_as_get(self):
        calls = []

        def fake_fetch(url, method, timeout):
            calls.append(method)
            if method == "HEAD":
                return 405, url, None
            return 200, url, None

        status, _detail = classify_url("https://example.invalid/no-head", fake_fetch)
        self.assertEqual(status, "reachable")
        self.assertEqual(calls, ["HEAD", "GET"])

    def test_a_connection_error_is_dead(self):
        def fake_fetch(url, method, timeout):
            return None, None, "Name or service not known"

        status, detail = classify_url("https://example.invalid/nowhere", fake_fetch)
        self.assertEqual(status, "dead")
        self.assertIn("not known", detail)

    def test_a_404_is_dead(self):
        def fake_fetch(url, method, timeout):
            return 404, url, None

        status, detail = classify_url("https://example.invalid/gone", fake_fetch)
        self.assertEqual(status, "dead")
        self.assertIn("404", detail)

    def test_a_500_is_dead(self):
        def fake_fetch(url, method, timeout):
            return 500, url, None

        status, _detail = classify_url("https://example.invalid/broken", fake_fetch)
        self.assertEqual(status, "dead")

    def test_a_redirect_to_a_200_is_moved_not_reachable(self):
        def fake_fetch(url, method, timeout):
            return 200, "https://example.invalid/new-location", None

        status, detail = classify_url("https://example.invalid/old", fake_fetch)
        self.assertEqual(status, "moved")
        self.assertIn("new-location", detail)

    def test_a_bare_3xx_status_is_moved(self):
        def fake_fetch(url, method, timeout):
            return 301, "https://example.invalid/new", None

        status, _detail = classify_url("https://example.invalid/old", fake_fetch)
        self.assertEqual(status, "moved")

    def test_a_redirect_that_lands_on_a_404_is_dead_not_moved(self):
        def fake_fetch(url, method, timeout):
            return 404, "https://example.invalid/also-gone", None

        status, detail = classify_url("https://example.invalid/old", fake_fetch)
        self.assertEqual(status, "dead")
        self.assertIn("404", detail)


class DefaultFetchNeverRaisesTests(unittest.TestCase):
    """_default_fetch's whole contract is "report a failure as data,
    never raise" -- classify_url() and check() both rely on that to stay
    a report rather than a crash. Exercised through the real function
    (not an injected fake), because the thing under test is exactly its
    own exception handling; this still makes no successful network call,
    since the URL is malformed before urllib gets far enough to send
    anything."""

    def test_a_malformed_url_is_reported_dead_not_raised(self):
        # The concrete case that surfaced this: a shell-variable
        # placeholder left in test fixture content
        # (http://127.0.0.1:${PORT}/...) parses as a URL syntactically
        # but fails deep inside http.client with InvalidURL, a class
        # neither HTTPError nor URLError.
        from tests.check_external_urls import _default_fetch

        status_code, final_url, error = _default_fetch(
            "http://127.0.0.1:${PORT}/", "HEAD", timeout=2
        )
        self.assertIsNone(status_code)
        self.assertIsNone(final_url)
        self.assertIsNotNone(error)

    def test_classify_url_reports_dead_for_a_malformed_url_via_the_real_fetch(self):
        status, detail = classify_url("http://127.0.0.1:${PORT}/")
        self.assertEqual(status, "dead")
        self.assertTrue(detail)


class CheckReportTests(unittest.TestCase):
    """check()'s own report assembly, with an injected fake fetch: still
    no network access, but exercising the full file-scan-to-report path
    as a script invocation would."""

    def test_report_names_the_file_and_line_for_each_url(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "example.md",
                "\n\nSee https://example.invalid/cited on line 3.\n",
            )

            def fake_fetch(url, method, timeout):
                return 200, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            output = buffer.getvalue()
            self.assertEqual(exit_code, 0)
            self.assertIn("REACHABLE", output)
            self.assertIn("https://example.invalid/cited", output)
            self.assertIn("docs/example.md:3", output)

    def test_exit_code_is_nonzero_when_any_url_is_dead(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "example.md", "https://example.invalid/gone\n")

            def fake_fetch(url, method, timeout):
                return 404, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            self.assertNotEqual(exit_code, 0)
            self.assertIn("DEAD", buffer.getvalue())

    def test_exit_code_is_zero_when_nothing_is_dead_even_with_a_move(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "example.md", "https://example.invalid/moved\n")

            def fake_fetch(url, method, timeout):
                return 200, "https://example.invalid/new", None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            self.assertEqual(exit_code, 0)
            self.assertIn("MOVED", buffer.getvalue())

    def test_summary_line_reports_the_distinct_url_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "example.md",
                "https://example.invalid/a\nhttps://example.invalid/b\n",
            )

            def fake_fetch(url, method, timeout):
                return 200, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                check(root, fake_fetch)

            self.assertIn("2 distinct external URL(s) checked", buffer.getvalue())


if __name__ == "__main__":
    unittest.main()
