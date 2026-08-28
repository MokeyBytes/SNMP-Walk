"""Tests for tests/check_external_urls.py, the opt-in external-URL checker
(decision 85).

Hermetic by construction: every test that would otherwise touch the
network instead injects a fake `fetch` function into classify_url()/
check(), matching the seam check_external_urls.py itself defines
(FetchFn). No test in this file makes a real request; CI never runs this
checker at all, and this suite exists to prove its parsing and reporting
logic without needing network access to do it.

Two placeholder domains are used on purpose, for two different jobs:
"docs.snmpwalk-fixture.io" stands in for an ordinary real citation, used
wherever a test needs find_external_urls()/check() to actually find and
process a URL (extraction, punctuation-stripping, report assembly). RFC
2606 reserved names (example.invalid and friends) are used only in
UrlExclusionTests, where the point is that they must NOT be found -- a
reserved domain is what this repository's own fixtures elsewhere
legitimately use for "not a real address", and the checker must not
mistake that convention for a live citation (decisions 93, 98).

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

FIXTURE_DOMAIN = "docs.snmpwalk-fixture.io"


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
                f"IF-MIB,ifDescr,https://{FIXTURE_DOMAIN}/MIB.my\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn(f"https://{FIXTURE_DOMAIN}/MIB.my", first_seen)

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
            _write(root / "docs" / "note.md", f"See https://{FIXTURE_DOMAIN}/page.\n")
            _, first_seen = find_external_urls(root)
            self.assertIn(f"https://{FIXTURE_DOMAIN}/page", first_seen)
            self.assertNotIn(f"https://{FIXTURE_DOMAIN}/page.", first_seen)

    def test_a_url_in_a_markdown_paren_is_not_truncated_early(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "README.md",
                f"[link](https://{FIXTURE_DOMAIN}/a/b/c)\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertIn(f"https://{FIXTURE_DOMAIN}/a/b/c", first_seen)

    def test_the_same_url_repeated_is_reported_once_at_its_first_location(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "a.md",
                f"First mention: https://{FIXTURE_DOMAIN}/shared\n",
            )
            _write(
                root / "docs" / "b.md",
                f"Second mention: https://{FIXTURE_DOMAIN}/shared\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertEqual(
                sum(1 for u in first_seen if u == f"https://{FIXTURE_DOMAIN}/shared"), 1
            )

    def test_a_url_embedded_in_a_shell_default_value_expansion_is_skipped_not_truncated(self):
        # mibs/fetch-mibs.sh's real shape: the default URL sits directly
        # inside `${VAR:-URL}`. Reporting the prefix up to the opening
        # `${` is worse than reporting nothing: mibs/fetch-mibs.sh:15 and
        # .github/workflows/ci-entrypoint.sh:75 both 404 at exactly that
        # truncated prefix (decision 98). The whole match must be
        # skipped, neither the truncated form nor a form that swallows
        # the closing brace should ever appear.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "mibs" / "fetch-mibs.sh",
                'BASE_URL="${CISCO_MIB_BASE_URL:-https://raw.githubusercontent.com/'
                'cisco/cisco-mibs/main/v2}"\n',
            )
            _, first_seen = find_external_urls(root)
            self.assertNotIn(
                "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2",
                first_seen,
            )
            self.assertNotIn(
                "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2}",
                first_seen,
            )

    def test_a_url_followed_by_a_string_escape_is_skipped_not_fused_with_the_next(self):
        # The shape that surfaced this: a Python string literal whose
        # source text contains a literal backslash-n (not a real
        # newline), immediately between two URLs. Without excluding
        # backslash from the URL character class, this becomes one
        # fabricated 60-character URL spanning both (decision 98).
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "note.md",
                f"https://{FIXTURE_DOMAIN}/a\\nhttps://{FIXTURE_DOMAIN}/b\\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertNotIn(
                f"https://{FIXTURE_DOMAIN}/a\\nhttps://{FIXTURE_DOMAIN}/b", first_seen
            )
            self.assertNotIn(f"https://{FIXTURE_DOMAIN}/a", first_seen)
            self.assertNotIn(f"https://{FIXTURE_DOMAIN}/b", first_seen)

    def test_a_url_prefix_before_an_angle_bracket_placeholder_is_skipped(self):
        # docs/07's real shape: `.../v2/<MODULE>.my`, a prose placeholder
        # for "whatever module you're fetching", not a literal address.
        # The prefix up to the bracket 404s on its own.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "note.md",
                "at `https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/<MODULE>.my`.\n",
            )
            _, first_seen = find_external_urls(root)
            self.assertNotIn(
                "https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/",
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

    def test_this_checkers_own_source_and_test_file_are_excluded_from_scanning(self):
        # check_external_urls.py's own docstring, and this test file's
        # own fixtures, both quote illustrative URLs to explain the
        # checker's rules. Scanning the real, installed copies of either
        # file must not attribute any URL to them: that is what "the
        # checker does not grade its own fixtures" (decision 93) means in
        # practice, and it is the actual source of the 22-of-57 fabricated
        # findings a version of this checker without this guard produced.
        repo_root = Path(__file__).resolve().parent.parent
        checker_path = repo_root / "tests" / "check_external_urls.py"
        own_test_path = repo_root / "tests" / "test_check_external_urls.py"
        _, first_seen = find_external_urls(repo_root)
        # Not vacuous: this repository cites plenty of real URLs
        # elsewhere, so an extractor that (by mutation) finds nothing at
        # all anywhere must not pass this loop by never running it.
        self.assertGreater(len(first_seen), 0)
        for url, (path, _lineno) in first_seen.items():
            self.assertNotEqual(
                path, checker_path, f"{url} was attributed to its own checker source"
            )
            self.assertNotEqual(
                path, own_test_path, f"{url} was attributed to this checker's own test file"
            )


class UrlExclusionTests(unittest.TestCase):
    """What find_external_urls() must never report, even though the text
    matches URL_PATTERN cleanly: RFC 2606 reserved documentation domains,
    loopback addresses, and RFC 1918 private addresses (decisions 93, 98,
    99). None of these are real citations a reader could follow; they are
    either this repository's own fixture convention for "not a real
    address" or a local throwaway endpoint, and reporting one as REACHABLE
    or DEAD is noise either way."""

    def _found(self, url: str) -> bool:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "note.md", f"See {url} for details.\n")
            _, first_seen = find_external_urls(root)
            return url in first_seen

    def test_example_invalid_is_excluded(self):
        self.assertFalse(self._found("https://example.invalid/page"))

    def test_example_com_is_excluded(self):
        self.assertFalse(self._found("https://example.com/page"))

    def test_a_subdomain_of_example_org_is_excluded(self):
        self.assertFalse(self._found("https://docs.example.org/page"))

    def test_a_dot_test_domain_is_excluded(self):
        self.assertFalse(self._found("https://mib-archive.test/page"))

    def test_loopback_ipv4_is_excluded(self):
        self.assertFalse(self._found("http://127.0.0.1:8080/status"))

    def test_rfc1918_10_slash_8_is_excluded(self):
        self.assertFalse(self._found("http://10.0.0.5/agent"))

    def test_rfc1918_192_168_is_excluded(self):
        self.assertFalse(self._found("http://192.168.1.1/admin"))

    def test_an_ordinary_public_domain_is_not_excluded(self):
        # The exclusion is narrow, not a blanket "unrecognised domain"
        # filter: a real, resolvable-looking domain must still be found.
        self.assertTrue(self._found(f"https://{FIXTURE_DOMAIN}/page"))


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

    def test_a_403_is_refused_not_dead(self):
        # decision 9: cisco.com refuses automated fetches but serves a
        # real browser; decision 99: that is its own state, Refused, not
        # a dead citation to go replace.
        def fake_fetch(url, method, timeout):
            return 403, url, None

        status, detail = classify_url("https://example.invalid/no-robots", fake_fetch)
        self.assertEqual(status, "refused")
        self.assertIn("403", detail)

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

    def test_timeout_is_threaded_through_to_fetch(self):
        seen = []

        def fake_fetch(url, method, timeout):
            seen.append(timeout)
            return 200, url, None

        classify_url("https://example.invalid/ok", fake_fetch, timeout=45)
        self.assertEqual(seen, [45])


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
                f"\n\nSee https://{FIXTURE_DOMAIN}/cited on line 3.\n",
            )

            def fake_fetch(url, method, timeout):
                return 200, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            output = buffer.getvalue()
            self.assertEqual(exit_code, 0)
            self.assertIn("REACHABLE", output)
            self.assertIn(f"https://{FIXTURE_DOMAIN}/cited", output)
            self.assertIn("docs/example.md:3", output)

    def test_exit_code_is_nonzero_when_any_url_is_dead(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "example.md", f"https://{FIXTURE_DOMAIN}/gone\n")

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
            _write(root / "docs" / "example.md", f"https://{FIXTURE_DOMAIN}/moved\n")

            def fake_fetch(url, method, timeout):
                return 200, f"https://{FIXTURE_DOMAIN}/new", None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            self.assertEqual(exit_code, 0)
            self.assertIn("MOVED", buffer.getvalue())

    def test_exit_code_is_zero_for_a_refused_citation(self):
        # decision 99: a refusal must not redden the run the way a dead
        # citation does.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root / "docs" / "example.md", f"https://{FIXTURE_DOMAIN}/no-robots\n")

            def fake_fetch(url, method, timeout):
                return 403, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                exit_code = check(root, fake_fetch)

            self.assertEqual(exit_code, 0)
            output = buffer.getvalue()
            self.assertIn("REFUSED", output)
            self.assertIn("1 refused", output)

    def test_summary_line_reports_the_distinct_url_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root / "docs" / "example.md",
                f"https://{FIXTURE_DOMAIN}/a\nhttps://{FIXTURE_DOMAIN}/b\n",
            )

            def fake_fetch(url, method, timeout):
                return 200, url, None

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                check(root, fake_fetch)

            self.assertIn("2 distinct external URL(s) checked", buffer.getvalue())

    def test_an_empty_directory_fails_rather_than_reporting_a_clean_zero(self):
        # A check that reports success having examined nothing has failed,
        # not passed (CONTEXT.md's definition of "check", decision 96): a
        # mistyped ROOT or an empty tree must not print a reassuring "0
        # dead" and exit 0.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def fake_fetch(url, method, timeout):
                return 200, url, None

            buffer = io.StringIO()
            err_buffer = io.StringIO()
            with redirect_stdout(buffer):
                from contextlib import redirect_stderr

                with redirect_stderr(err_buffer):
                    exit_code = check(root, fake_fetch)

            self.assertNotEqual(exit_code, 0)
            self.assertIn("no external URL", err_buffer.getvalue())


class MainArgParsingTests(unittest.TestCase):
    """main()'s usage block advertises --timeout SECONDS; this proves it
    is actually implemented rather than silently swallowed into ROOT."""

    def test_timeout_flag_with_a_separate_value_is_parsed(self):
        from tests.check_external_urls import _parse_args

        root_arg, timeout = _parse_args(["check_external_urls.py", "--timeout", "30", "."])
        self.assertEqual(root_arg, ".")
        self.assertEqual(timeout, 30.0)

    def test_timeout_flag_with_equals_syntax_is_parsed(self):
        from tests.check_external_urls import _parse_args

        root_arg, timeout = _parse_args(["check_external_urls.py", "--timeout=5", "."])
        self.assertEqual(root_arg, ".")
        self.assertEqual(timeout, 5.0)

    def test_root_alone_still_works(self):
        from tests.check_external_urls import _parse_args

        root_arg, timeout = _parse_args(["check_external_urls.py", "."])
        self.assertEqual(root_arg, ".")
        self.assertEqual(timeout, 10)

    def test_no_arguments_leaves_root_unset(self):
        from tests.check_external_urls import _parse_args

        root_arg, _timeout = _parse_args(["check_external_urls.py"])
        self.assertIsNone(root_arg)


if __name__ == "__main__":
    unittest.main()
