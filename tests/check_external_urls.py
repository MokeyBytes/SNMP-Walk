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

import ipaddress
import re
import sys
import urllib.error
import urllib.request
from collections.abc import Callable
from pathlib import Path
from urllib.parse import urlsplit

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
# not otherwise a character any URL in this repository uses. '$', '{',
# '}' and '\' are excluded too, but for a different reason than the rest
# of the class: those four characters mark a match as sitting inside a
# shell parameter expansion (`${VAR:-https://.../v2}`) or a string
# escape (a literal "\n" in a source file, not a real line break), so the
# character right after wherever the match stops is inspected below and
# the whole match is discarded rather than reported truncated (decision
# 98) -- a shorter URL that happens to 404 is a worse answer than no
# answer at all.
URL_PATTERN = re.compile(r"https?://[^\s<>\"'),\]`${}\\]+")

# The set of characters that, found immediately after a match, mean the
# match abutted a shell expansion, a string escape, or an angle-bracket
# placeholder (docs/07's own `.../v2/<MODULE>.my` convention) rather than
# ending where the URL actually ends. See URL_PATTERN's comment.
ABUTTING_EXPANSION_OR_ESCAPE = set("${}\\<")

# Stripped from the end of a match after the fact: punctuation that is
# legitimately part of some URLs (a trailing '/' is common and kept) but
# is overwhelmingly sentence or markup punctuation when it trails one,
# e.g. "see https://example.invalid/page." or "(https://example.invalid)".
TRAILING_PUNCTUATION = ".,;:!?`"

# RFC 2606 reserves these for documentation and examples: never real,
# never fetchable, and exactly what this checker's own test fixtures use
# for a URL that must be found by extraction but must never be dialled.
# A citation that genuinely uses one of these would be a defect in the
# citation, not something worth a network round trip to confirm is dead.
RESERVED_DOMAINS = {"example.com", "example.net", "example.org"}
RESERVED_TLDS = {"test", "example", "invalid", "localhost"}


def _is_reserved_or_private(url: str) -> bool:
    """True for a URL this checker must never report at all: an RFC 2606
    reserved documentation domain (or TLD), a loopback address, or an
    RFC 1918 private address. These are never real citations -- they are
    either this suite's own hermetic test fixtures or a local throwaway
    endpoint a fixture happens to embed -- and reporting them as findings
    is exactly the "scans its own test file" defect decision 93 and 98
    name."""
    try:
        hostname = urlsplit(url).hostname
    except ValueError:
        return False
    if not hostname:
        return False
    hostname = hostname.lower()
    if hostname in RESERVED_DOMAINS or any(
        hostname.endswith("." + domain) for domain in RESERVED_DOMAINS
    ):
        return True
    if hostname.rsplit(".", 1)[-1] in RESERVED_TLDS:
        return True
    try:
        address = ipaddress.ip_address(hostname)
    except ValueError:
        return False
    return address.is_loopback or address.is_private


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
    (tests/_scan_scope.py, decision 71), minus this script and its own
    test file (whose illustrative URLs are fixtures, not citations -- the
    same "does not grade its own fixtures" rule decision 93 states): no
    extension allowlist otherwise, so a URL quoted in a CSV, a doc, or a
    script is treated the same way."""
    mode_description, candidates = scan_scope(root)
    own_paths = {
        Path(__file__).resolve(),
        Path(__file__).resolve().parent / "test_check_external_urls.py",
    }

    first_seen: dict[str, tuple[Path, int]] = {}
    for path in candidates:
        if not path.is_file():
            continue
        if path.resolve() in own_paths:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for lineno, line in enumerate(text.splitlines(), start=1):
            for match in URL_PATTERN.finditer(line):
                end = match.end()
                if end < len(line) and line[end] in ABUTTING_EXPANSION_OR_ESCAPE:
                    # The match stopped only because it hit a shell
                    # expansion or an escape, not because the URL itself
                    # ended there. What is left is a prefix that resolves
                    # to something else entirely (decision 98), so this
                    # is skipped outright rather than reported truncated.
                    continue
                url = match.group(0).rstrip(TRAILING_PUNCTUATION)
                if _is_reserved_or_private(url):
                    continue
                if url not in first_seen:
                    first_seen[url] = (path, lineno)
    return mode_description, first_seen


def classify_url(
    url: str, fetch: FetchFn = _default_fetch, timeout: float = DEFAULT_TIMEOUT
) -> tuple[str, str]:
    """Return (status, detail): status is "reachable", "moved", "refused"
    or "dead". HEAD first, retried as GET only when the host answers 405
    (method not allowed) to HEAD -- some servers refuse HEAD outright but
    serve GET fine, and treating that as dead would be wrong.

    403 is reported as "refused", never "dead": a source that answers
    with an explicit refusal is present and correct, only unreachable to
    an automated request (decision 9's cisco.com, decision 99's Refused).
    Collapsing it into "dead" tells a reader to go replace a citation
    that is not broken."""
    status_code, final_url, error = fetch(url, "HEAD", timeout)
    if status_code == 405:
        status_code, final_url, error = fetch(url, "GET", timeout)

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
    if status_code == 403:
        return "refused", "HTTP 403, present and reachable by a person, refuses automation"
    detail = f"HTTP {status_code}"
    if redirected:
        detail += f" (after redirecting to {final_url})"
    return "dead", detail


def check(root: Path, fetch: FetchFn = _default_fetch, timeout: float = DEFAULT_TIMEOUT) -> int:
    mode_description, first_seen = find_external_urls(root)

    if not first_seen:
        print(
            f"check_external_urls: FAILED -- no external URL(s) found under "
            f"{root} ({mode_description}); an empty result must never pass "
            "as a clean run",
            file=sys.stderr,
        )
        return 1

    counts = {"reachable": 0, "moved": 0, "refused": 0, "dead": 0}
    for url in sorted(first_seen):
        path, lineno = first_seen[url]
        status, detail = classify_url(url, fetch, timeout)
        counts[status] += 1
        rel = path.relative_to(root)
        print(f"{status.upper():9s} {url} ({detail}) [{rel}:{lineno}]")

    print(
        f"\n{len(first_seen)} distinct external URL(s) checked ({mode_description}): "
        f"{counts['reachable']} reachable, {counts['moved']} moved, "
        f"{counts['refused']} refused, {counts['dead']} dead"
    )
    return 1 if counts["dead"] else 0


def find_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def _parse_args(argv: list[str]) -> tuple[str | None, float]:
    """Return (root_arg, timeout): root_arg is the positional ROOT, or
    None when omitted; timeout is DEFAULT_TIMEOUT unless overridden by
    --timeout SECONDS."""
    root_arg: str | None = None
    timeout = DEFAULT_TIMEOUT
    remaining = argv[1:]
    i = 0
    while i < len(remaining):
        arg = remaining[i]
        if arg == "--timeout":
            i += 1
            if i >= len(remaining):
                raise ValueError("--timeout requires a SECONDS value")
            timeout = float(remaining[i])
        elif arg.startswith("--timeout="):
            timeout = float(arg.split("=", 1)[1])
        elif not arg.startswith("--"):
            root_arg = arg
        i += 1
    return root_arg, timeout


def main(argv: list[str]) -> int:
    try:
        root_arg, timeout = _parse_args(argv)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    root = Path(root_arg).resolve() if root_arg else find_repo_root()
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        return 2
    return check(root, timeout=timeout)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
