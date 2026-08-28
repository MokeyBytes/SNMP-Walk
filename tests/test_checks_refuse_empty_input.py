"""Every checker in tests/ must refuse to pass having examined nothing.

Decision 101: this exact shape -- a gate reporting success against an
empty input -- has been found and fixed four separate times in this
repository (``make lint``, decision 84; ``check_external_urls.py``,
decision 96; the install-document verifier; and, most recently,
``check_links.py``). Remembering the rule has not worked, so this test
makes it structural: it discovers every ``tests/check_*.py`` script by
glob, runs each against a directory containing nothing for it to check,
and asserts every one of them refuses (a non-zero exit) rather than
reporting a clean pass. A checker added later is covered automatically,
because nobody has to remember to add it here.

check_external_urls.py is the one checker in this set that talks to the
network on a non-empty tree. CheckExternalUrlsHermeticOnEmptyInputTests
confirms directly, rather than assuming from the empty-input exit code
alone, that it never opens a socket when handed nothing to check.

Standard library only (unittest, not pytest), per the effort's constraint
that everything must run on a stock enterprise host with no packages
installed.
"""

from __future__ import annotations

import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent

# Discovered, not listed: a hand-written list is exactly how the fifth
# instance of this defect class gets in (decision 101).
CHECKER_SCRIPTS = sorted(TESTS_DIR.glob("check_*.py"))


class EveryCheckerRefusesEmptyInputTests(unittest.TestCase):
    def test_at_least_one_checker_was_discovered(self):
        # A guard on the discovery mechanism itself: if this ever finds
        # zero scripts, every test below would vacuously "pass" having
        # examined nothing, which is the exact failure this file exists
        # to close off.
        self.assertTrue(
            CHECKER_SCRIPTS,
            f"no tests/check_*.py scripts found under {TESTS_DIR}",
        )

    def test_every_checker_refuses_an_empty_directory(self):
        for checker in CHECKER_SCRIPTS:
            with self.subTest(checker=checker.name):
                with tempfile.TemporaryDirectory() as tmp:
                    result = subprocess.run(
                        [sys.executable, str(checker), tmp],
                        capture_output=True,
                        text=True,
                        timeout=30,
                        check=False,
                    )
                    self.assertNotEqual(
                        result.returncode,
                        0,
                        f"{checker.name} exited 0 against an empty directory "
                        f"(examined nothing and reported success):\n"
                        f"{result.stdout}{result.stderr}",
                    )


class CheckExternalUrlsHermeticOnEmptyInputTests(unittest.TestCase):
    """check_external_urls.py is the one checker under test here that
    makes real network calls on a populated tree. Against an empty
    directory it must fail before the first fetch, not merely before a
    successful one, or this suite would make live network requests every
    time it runs."""

    def test_no_socket_is_opened_when_nothing_is_found_to_check(self):
        sys.path.insert(0, str(TESTS_DIR.parent))
        from tests import check_external_urls  # noqa: PLC0415

        def _blocked_connect(self, *_args, **_kwargs):
            raise AssertionError(
                "check_external_urls attempted a network connection "
                "against an empty directory"
            )

        original_connect = socket.socket.connect
        socket.socket.connect = _blocked_connect
        try:
            with tempfile.TemporaryDirectory() as tmp:
                returncode = check_external_urls.check(Path(tmp))
        finally:
            socket.socket.connect = original_connect

        self.assertNotEqual(returncode, 0)


if __name__ == "__main__":
    unittest.main()
