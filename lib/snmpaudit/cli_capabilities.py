"""Local net-snmp client capability detection (decision 20, decision 63; the
``SubprocessBackend`` counterpart of ``lib.snmpaudit.capabilities``, which
answers the same question for ``PysnmpBackend``).

``lib.snmpaudit.capabilities`` asks "does the installed ``pysnmp`` expose
this algorithm constant?" That is the wrong question for
``SubprocessBackend``: it never imports ``pysnmp`` at all, it shells out to
the net-snmp binaries already on this machine's ``PATH``, and *their* age is
what actually limits it. macOS's bundled net-snmp 5.6.2.1 offers only
``MD5``/``SHA`` for authentication and ``DES``/``AES`` for privacy; RHEL 8
and newer offer the full RFC 7860 ``SHA-2`` family and ``AES-192``/``256``.
Asking for an algorithm the local client cannot provide, with nothing
checking first, reaches net-snmp itself, which fails with its own flag or
crypto error, indistinguishable three frames down from a rejected
credential.

This mirrors ``lib/snmp_common.sh``'s own ``_snmp_client_protocols`` /
``snmp_require_protocol`` exactly, including its choice to query
``snmpwalk --help``: every net-snmp client tool documents the same v3
auth/priv option set, and ``--help`` needs no network access, so this never
blocks on an unreachable agent. Only ``snmpwalk`` is queried, not whichever
tool a given call is about to run, so this works the same whether the
caller is about to call ``snmpget`` or ``snmpbulkwalk``.

Names passed in here must already be net-snmp's own token spelling
(``SHA-256``, not ``SHA256``): ``SubprocessBackend`` converts through its
own ``_cli_auth_token``/``_cli_priv_token`` before calling this module, the
same translation it already uses to build ``snmp.conf``.
"""

from __future__ import annotations

import re
import subprocess

_HELP_TOOL = "snmpwalk"

_AUTH_PATTERN = re.compile(r"authentication protocol \(([^)]*)\)")
_PRIV_PATTERN = re.compile(r"privacy protocol \(([^)]*)\)")

_LABELS = {"auth": "authentication", "priv": "privacy"}


class ClientCapabilityError(Exception):
    """This machine's net-snmp client does not support a requested v3
    auth or privacy algorithm, or its ``--help`` output could not be read
    at all. No request was sent: this is a limitation of the client on
    this machine, not a rejected credential, and is deliberately not a
    ``WalkError`` so a caller cannot mistake it for one."""


def _run_help(args: list[str]) -> str:
    """Run ``snmpwalk`` with the given arguments and return stdout and
    stderr combined, in that order, matching the bash toolkit's own
    ``2>&1`` capture. This net-snmp build prints both ``--help`` and
    ``--version`` output to stderr; a future build that used stdout
    instead must keep working too. Returns the empty string, rather than
    raising, when the binary is not on ``PATH`` at all: the caller treats
    an empty result the same as any other unparseable output and fails
    closed.
    """
    try:
        result = subprocess.run(
            [_HELP_TOOL, *args], capture_output=True, text=True, check=False
        )
    except FileNotFoundError:
        return ""
    return (result.stdout or "") + (result.stderr or "")


def _help_text() -> str:
    return _run_help(["--help"])


def _client_version() -> str:
    """The first line of ``snmpwalk --version``, e.g.
    ``"NET-SNMP version: 5.6.2.1"``. Falls back to a plain description
    when the binary cannot be found or the call produced nothing, so the
    refusal message always names *something*, never an empty parenthesis.
    """
    text = _run_help(["--version"]).strip()
    if not text:
        return f"{_HELP_TOOL} not found on PATH"
    return text.splitlines()[0]


def _client_protocols(kind: str) -> list[str] | None:
    """The protocol names this client's ``-a`` (``kind="auth"``) or ``-x``
    (``kind="priv"``) flag accepts, parsed from ``snmpwalk --help``.
    ``None``, not an empty list, means the expected
    ``"... protocol (A|B|...)"`` shape was not found in the help output at
    all: an empty list would mean "the client offers nothing", which is a
    different, false claim from "this output could not be read". Callers
    must fail closed on ``None`` rather than treat it as "nothing
    supported" or "everything supported".
    """
    pattern = _AUTH_PATTERN if kind == "auth" else _PRIV_PATTERN
    match = pattern.search(_help_text())
    if match is None:
        return None
    return [name.strip() for name in match.group(1).split("|") if name.strip()]


def client_auth_protocols() -> list[str] | None:
    """Authentication protocol names this machine's net-snmp client
    offers, or ``None`` if that could not be determined."""
    return _client_protocols("auth")


def client_priv_protocols() -> list[str] | None:
    """Privacy protocol names this machine's net-snmp client offers, or
    ``None`` if that could not be determined."""
    return _client_protocols("priv")


def _require_protocol(kind: str, want: str) -> None:
    label = _LABELS[kind]
    available = _client_protocols(kind)
    if available is None:
        raise ClientCapabilityError(
            f"could not determine what {label} protocols this machine's "
            f"{_HELP_TOOL} supports: its --help output did not contain the "
            f"expected \"{label} protocol (...)\" text. Refusing to guess "
            f"whether {want!r} is supported: no request was sent. Run "
            f"`{_HELP_TOOL} --help` yourself to see what changed, or use "
            "PysnmpBackend instead."
        )
    if want in available:
        return
    version = _client_version()
    raise ClientCapabilityError(
        f"this machine's SNMP client ({version}) does not support {label} "
        f"protocol {want!r}. It offers: {', '.join(available) or '(none detected)'}. "
        "This is a limitation of the client on THIS machine, not a rejected "
        "credential: no request was sent. Pick one of the algorithms above, "
        "or run this against a newer net-snmp build."
    )


def require_auth_protocol(want: str) -> None:
    """Raise ``ClientCapabilityError`` unless this machine's net-snmp
    client's ``-a`` flag accepts ``want`` (net-snmp's own token spelling,
    e.g. ``"SHA-256"``)."""
    _require_protocol("auth", want)


def require_priv_protocol(want: str) -> None:
    """Raise ``ClientCapabilityError`` unless this machine's net-snmp
    client's ``-x`` flag accepts ``want`` (net-snmp's own token spelling,
    e.g. ``"AES-256"``)."""
    _require_protocol("priv", want)
