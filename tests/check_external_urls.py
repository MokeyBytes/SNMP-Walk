#!/usr/bin/env python3
"""Report whether the external URLs this repository cites still answer.

Decision 85 draws the line the merge gate needed: tests/check_links.py
checks relative links only, because a transient network failure must
never redden a merge. The lookup URLs a citation actually depends on --
overwhelmingly reference/oids.csv's own source_url column, plus the
handful of RFC/IANA/vendor links quoted in prose -- get their own,
separate, opt-in checker instead. This is that checker. It is never
called from make check or make lint, and CI never runs it; run it by
hand when a citation looks stale (see CONTRIBUTING.md).

For every distinct ``http://`` or ``https://`` URL found in a tracked (or
untracked-but-not-ignored) file, this issues a HEAD request, retrying
with GET when a host responds 405 (method not allowed) to HEAD, and
reports one of three outcomes:

    REACHABLE  the URL answered 2xx at the address as written.
    MOVED      the URL answered, but only after a redirect elsewhere, or
               answered a 3xx directly.
    DEAD       the URL raised a connection-level error, or answered 4xx
               or 5xx even after following any redirect.

Every result names the file and line the URL was first found at, so a
DEAD or MOVED result is something to go act on, not just a datum.

Usage:
    check_external_urls.py [ROOT] [--timeout SECONDS]

ROOT defaults to the repository root. Standard library only, so this
runs unmodified on a stock enterprise host; the network calls this makes
are the only network access anything in tests/ performs.
"""

from __future__ import annotations

import re
import sys
import urllib.error
import urllib.request
from collections.abc import Callable
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests._scan_scope import scan_scope

DEFAULT_TIMEOUT = 10

# http(s)://... up to the first whitespace or a character that is almost
# always trailing punctuation/markup rather than part of the URL itself
# (a closing paren from markdown link syntax, a quote from a CSV or HTML
# attribute, a backtick closing an inline-code or RST double-backtick
# span). A comma ends the match outright, not merely trims from the end:
# reference/oids.csv's own source_url column is immediately followed by
# ",no" or ",yes" (the table_root column) with no space, and a comma is
# not otherwise a character any URL in this repository uses. '$', '{'
# and '}' end it too: mibs/fetch-mibs.sh embeds its default URL directly
# inside a shell parameter expansion (`${VAR:-https://.../v2}`), and
# excluding those recovers the real, checkable URL from that shape
# instead of sweeping the closing brace in as though it were part of the
# path.
URL_PATTERN = re.compile(r"https?://[^\s<>\"'),\]`${}]+")

# Stripped from the end of a match after the fact: punctuation that is
# legitimately part of some URLs (a trailing '/' is common and kept) but
# is overwhelmingly sentence or markup punctuation when it trails one,
# e.g. "see https://example.invalid/page." or "(https://example.invalid)".
TRAILING_PUNCTUATION = ".,;:!?`"

FetchFn = Callable[[str, str, float], tuple[int | None, str | None, str | None]]


def _default_fetch(
    url: str, method: str, timeout: float = DEFAULT_TIMEOUT
) -> tuple[int | None, str | None, str | None]:
    """Issue one real HTTP request. Returns (status_code, final_url,
    error): final_url is the address actually answered, which differs
    from url when a redirect was followed; error is a human-readable
    reason when the request never got a response at all (DNS failure,
    connection refused, timeout). Never raises: every failure this
    function itself can hit becomes part of the return value, since the
    boundary this module needs to mock in tests is exactly this
    function's behaviour, not exception handling around call sites."""
    request = urllib.request.Request(
        url,
        method=method,
        headers={"User-Agent": "snmp-walk-tutorial-external-link-checker/1.0"},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.geturl(), None
    except urllib.error.HTTPError as exc:
        return exc.code, exc.geturl(), None
    except urllib.error.URLError as exc:
        return None, None, str(exc.reason)
    except Exception as exc:  # noqa: BLE001 - deliberately broad: this
        # function's whole contract is "never raise, report the failure
        # as data instead" (see the docstring above). A malformed URL
        # this repository's own scan swept up -- a shell-variable
        # placeholder such as http://127.0.0.1:${PORT}/ inside a test
        # fixture, say -- must be reported dead, not crash the run.
        return None, None, str(exc)


def find_external_urls(root: Path) -> tuple[str, dict[str, tuple[Path, int]]]:
    """Return (mode_description, first_seen): every distinct http(s) URL
    found in a scanned file, mapped to the (path, line number) it was
    first found at. Scans the same file set check_oid_citations.py does
    (tests/_scan_scope.py, decision 71), minus this script itself: no
    extension allowlist, so a URL quoted in a CSV, a doc, or a script is
    treated the same way."""
    mode_description, candidates = scan_scope(root)
    checker_path = Path(__file__).resolve()

    first_seen: dict[str, tuple[Path, int]] = {}
    for path in candidates:
        if not path.is_file():
            continue
        if path.resolve() == checker_path:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for lineno, line in enumerate(text.splitlines(), start=1):
            for match in URL_PATTERN.finditer(line):
                url = match.group(0).rstrip(TRAILING_PUNCTUATION)
                if url not in first_seen:
                    first_seen[url] = (path, lineno)
    return mode_description, first_seen


def classify_url(url: str, fetch: FetchFn = _default_fetch) -> tuple[str, str]:
    """Return (status, detail): status is "reachable", "moved" or "dead".
    HEAD first, retried as GET only when the host answers 405 (method not
    allowed) to HEAD -- some servers refuse HEAD outright but serve GET
    fine, and treating that as dead would be wrong."""
    status_code, final_url, error = fetch(url, "HEAD", DEFAULT_TIMEOUT)
    if status_code == 405:
        status_code, final_url, error = fetch(url, "GET", DEFAULT_TIMEOUT)

    if error is not None:
        return "dead", error
    if status_code is None:
        return "dead", "no response"

    redirected = bool(final_url) and final_url != url
    if 200 <= status_code < 300:
        if redirected:
            return "moved", f"HTTP {status_code}, now at {final_url}"
        return "reachable", f"HTTP {status_code}"
    if 300 <= status_code < 400:
        detail = f"HTTP {status_code}"
        if final_url:
            detail += f", redirects to {final_url}"
        return "moved", detail
    detail = f"HTTP {status_code}"
    if redirected:
        detail += f" (after redirecting to {final_url})"
    return "dead", detail


def check(root: Path, fetch: FetchFn = _default_fetch) -> int:
    mode_description, first_seen = find_external_urls(root)

    counts = {"reachable": 0, "moved": 0, "dead": 0}
    for url in sorted(first_seen):
        path, lineno = first_seen[url]
        status, detail = classify_url(url, fetch)
        counts[status] += 1
        rel = path.relative_to(root)
        print(f"{status.upper():9s} {url} ({detail}) [{rel}:{lineno}]")

    print(
        f"\n{len(first_seen)} distinct external URL(s) checked ({mode_description}): "
        f"{counts['reachable']} reachable, {counts['moved']} moved, "
        f"{counts['dead']} dead"
    )
    return 1 if counts["dead"] else 0


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def main(argv: list[str]) -> int:
    args = [a for a in argv[1:] if not a.startswith("--")]
    root = Path(args[0]).resolve() if args else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
