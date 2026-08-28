"""The backend that needs no Python packages at all (decision 6): it shells
out to net-snmp's own ``snmpget`` and ``snmpbulkwalk``, so it runs on a
locked-down jump box where ``pip install`` is not an option, using
whatever net-snmp the host already has.

Returns exactly the same ``backends.Row`` structures as ``PysnmpBackend``
for the same request; ``tests/test_lib_python.py`` proves the two agree
against the lab.

Two things worth knowing before changing this file, both confirmed
directly against the offline lab:

- No secret reaches ``execve``'s argument list (decision 57). The community
  string and both SNMPv3 passphrases go into a ``snmp.conf`` this module
  writes to a process-private, mode-700 temporary directory, pointed at
  with ``SNMPCONFPATH``, mode 600 on the file itself, removed on exit
  including on exception. Command-line flags carry only what is not a
  secret: the target, the OID, the timeout/retries, and the SNMPv3 context
  if one is set. This closes a real gap the command-line flags this module
  used to build left open: net-snmp overwrites its own argv during option
  parsing, so a process listing (``ps``) never showed the secret, but
  execution auditing on the primary target records argv at ``execve``,
  before that overwrite happens, and ``set -x`` in a caller's shell prints
  it too. See ``docs/06-walking-with-python.md`` for both the mechanism
  and that limit.
- Every request pins ``MIBS=""`` and the ``-Oe``/``-Ot`` output flags, so
  the value net-snmp prints does not depend on which MIB files happen to
  be installed on this host (decision 58). Without that pin,
  ``ifAdminStatus`` prints ``up`` once IF-MIB is available and ``1`` when
  it is not, and this repository's own MIB-fetch script (a later slice)
  would silently change this module's output. Pinned this way, an
  enumerated INTEGER always renders as its raw number and a TimeTicks
  always renders as its raw hundredths-of-a-second count, matching what
  ``PysnmpBackend`` returns with no MIB loaded. ``render_octets`` (see
  ``backends/__init__.py``) then normalises OctetString values, including
  net-snmp's own quoting, the same way for both backends.
- Every ``get``/``walk`` checks a requested v3 auth/priv algorithm against
  what this machine's own net-snmp client actually advertises, through
  ``cli_capabilities``, before running ``snmpget``/``snmpbulkwalk`` at all
  (decision 20, decision 63). Without this, an algorithm this machine's
  client is too old to offer reaches net-snmp itself, which fails with its
  own flag or crypto error, indistinguishable three frames down from a
  rejected credential. ``PysnmpBackend`` checks its own client the same
  way, through ``capabilities``, against the installed ``pysnmp`` instead:
  the two checks ask different questions because the two backends shell
  out to, or import, different things.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
from contextlib import contextmanager

from .. import cli_capabilities
from ..credentials import Credentials
from ..errors import diagnose
from . import Row, WalkError, is_strict_descendant, render_octets

_NO_SUCH_MARKERS = ("No Such Instance", "No Such Object")
# net-snmp's own end-of-view text (decision 64): the signal that a walk-
# past-the-end line is fabricated, alongside the identifier check below.
# Needed because when the walk runs off the end of the *whole* tree
# partway through a column that does have data, this message carries the
# last real row's OID, which genuinely is a strict descendant of the
# requested prefix, so the identifier check alone lets it through.
_END_OF_VIEW_MARKER = "No more variables left in this MIB View"

# net-snmp's own -a/-x token spelling (see `snmpget --help`): plain names
# for the algorithms every net-snmp build has had for years, hyphenated
# names for the newer SHA-2 and wider-AES ones. Keyed without the hyphen
# (see _normalise_protocol_name below) so both this repository's
# credentials-file spellings resolve to the same entry. Not exercised live
# in this repository's own tests, because the offline lab has no SNMPv3
# user configured (it is a v1/v2c-only snmpsim fixture); see
# docs/06-walking-with-python.md.
_CLI_AUTH_TOKENS: dict[str, str] = {
    "MD5": "MD5",
    "SHA": "SHA",
    "SHA1": "SHA",
    "SHA224": "SHA-224",
    "SHA256": "SHA-256",
    "SHA384": "SHA-384",
    "SHA512": "SHA-512",
}

_CLI_PRIV_TOKENS: dict[str, str] = {
    "DES": "DES",
    "3DES": "3DES",
    "AES": "AES",
    "AES128": "AES",
    "AES192": "AES-192",
    "AES256": "AES-256",
}


def _normalise_protocol_name(name: str) -> str:
    return name.strip().upper().replace("-", "")


def _cli_auth_token(name: str) -> str:
    key = _normalise_protocol_name(name)
    if key not in _CLI_AUTH_TOKENS:
        from ..capabilities import CapabilityError

        raise CapabilityError(
            f"unknown authentication algorithm {name!r}. Supported names: "
            f"{', '.join(sorted(_CLI_AUTH_TOKENS))}."
        )
    return _CLI_AUTH_TOKENS[key]


def _cli_priv_token(name: str) -> str:
    key = _normalise_protocol_name(name)
    if key not in _CLI_PRIV_TOKENS:
        from ..capabilities import CapabilityError

        raise CapabilityError(
            f"unknown privacy algorithm {name!r}. Supported names: "
            f"{', '.join(sorted(_CLI_PRIV_TOKENS))}."
        )
    return _CLI_PRIV_TOKENS[key]


def _conf_directive_lines(credentials: Credentials) -> list[str]:
    """The ``snmp.conf`` directive lines carrying this ``Credentials``'
    version, identity and secrets (decision 57). Pure function: it never
    touches disk itself. ``_snmp_conf_environment`` below is what writes
    the result to a mode-600 file.
    """
    lines = [f"defVersion {credentials.version.removeprefix('v')}"]
    if credentials.version == "v2c":
        lines.append(f"defCommunity {credentials.community or ''}")
        return lines

    lines.append(f"defSecurityName {credentials.username or ''}")
    lines.append(f"defSecurityLevel {credentials.security_level}")
    if credentials.auth_protocol:
        lines.append(f"defAuthType {_cli_auth_token(credentials.auth_protocol)}")
        lines.append(f"defAuthPassphrase {credentials.auth_password or ''}")
    if credentials.priv_protocol:
        lines.append(f"defPrivType {_cli_priv_token(credentials.priv_protocol)}")
        lines.append(f"defPrivPassphrase {credentials.priv_password or ''}")
    return lines


def _non_secret_args(credentials: Credentials) -> list[str]:
    """Everything a request needs that is not a secret and therefore may
    sit in argv: only the SNMPv3 context, if one is set. Version,
    community, username, security level and both passphrases all come
    from the ``snmp.conf`` ``_conf_directive_lines`` builds instead; none
    of them belong here (decision 57).
    """
    args: list[str] = []
    if credentials.context:
        args += ["-n", credentials.context]
    return args


@contextmanager
def _snmp_conf_environment(credentials: Credentials):
    """Yield an environment mapping with ``SNMPCONFPATH`` pointed at a
    freshly created, process-private ``snmp.conf`` carrying this
    ``Credentials``' secrets, so they never reach ``execve``'s argument
    list (decision 57). The directory is mode 700, the file mode 600, both
    created with ``tempfile.mkdtemp`` outside this repository, and both
    removed on exit, including when the caller raises.
    """
    tmpdir = tempfile.mkdtemp(prefix="snmpaudit-conf-")
    try:
        os.chmod(tmpdir, 0o700)
        conf_path = os.path.join(tmpdir, "snmp.conf")
        text = "\n".join(_conf_directive_lines(credentials)) + "\n"
        fd = os.open(conf_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "w") as handle:
                handle.write(text)
        except BaseException:
            os.close(fd)
            raise
        env = dict(os.environ)
        env["SNMPCONFPATH"] = tmpdir
        # MIBS="" pins value rendering (decision 58): see the module
        # docstring above for why this must not depend on installed MIBs.
        env["MIBS"] = ""
        yield env
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def _strip_leading_dot(text: str) -> str:
    return text.removeprefix(".")


_HEX_OCTET = re.compile(r"^[0-9A-Fa-f]{2}$")
_BARE_OID_VALUE = re.compile(r"^\.\d+(?:\.\d+)*$")


def _looks_like_hex_octets(text: str) -> bool:
    """Whether ``text`` (the content between net-snmp's own quotes,
    unstripped) is a genuine hex dump rather than a printable string that
    merely happens to look like one, such as the two-character hardware
    revision ``A0`` (decision 65). Token shape alone cannot tell the two
    apart: net-snmp's real signal is that a hex dump carries a trailing
    space before the closing quote (one after every octet, including the
    last), which no printable string does.
    """
    if not text.endswith(" "):
        return False
    tokens = text.split()
    return bool(tokens) and all(_HEX_OCTET.match(token) for token in tokens)


def _normalise_cli_value(raw: str) -> str:
    """Turn one of net-snmp's ``-Oqnet`` value renderings into this
    repository's pinned form (decision 58): strip the quotes net-snmp puts
    around every OctetString with ``MIBS=""`` pinned, decoding its
    space-separated hex-octet fallback for non-printable ones through the
    same ``render_octets`` ``PysnmpBackend`` uses; strip the leading dot
    net-snmp always prints in front of an OID-valued object. Everything
    else (a raw enumerated INTEGER, a raw TimeTicks count) is pinned by
    ``-Oe``/``-Ot`` already and needs no further change here.
    """
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        inner = raw[1:-1]
        if _looks_like_hex_octets(inner):
            octets = bytes(int(token, 16) for token in inner.split())
            return render_octets(octets)
        return inner
    if _BARE_OID_VALUE.match(raw):
        return _strip_leading_dot(raw)
    return raw


def _is_absent_marker(value: str) -> bool:
    return any(marker in value for marker in _NO_SUCH_MARKERS)


class SubprocessBackend:
    """Walks and gets by shelling out to net-snmp's own client tools.

    Needs ``snmpget`` and ``snmpbulkwalk`` on ``PATH``; needs nothing
    installed via pip.
    """

    def __init__(
        self,
        host: str,
        port: int,
        credentials: Credentials,
        timeout: int = 2,
        retries: int = 1,
    ) -> None:
        self._host = host
        self._port = port
        self._credentials = credentials
        self._timeout = timeout
        self._retries = retries

    def _target_args(self) -> list[str]:
        return [
            "-t", str(self._timeout),
            "-r", str(self._retries),
            # -Oe: enums print numerically; -Ot: TimeTicks print as a raw
            # count. Both pin rendering against installed MIBs (decision
            # 58; see the module docstring).
            "-Oqnet",
            f"{self._host}:{self._port}",
        ]

    def _check_client_capabilities(self) -> None:
        """Refuse before ever running net-snmp, if this machine's own
        client cannot perform a requested v3 algorithm (decision 20,
        decision 63). A v2c request, or a v3 request with no auth/priv
        protocol set (``noAuthNoPriv``), triggers no check at all: there is
        no client-side algorithm to have an opinion about.
        """
        credentials = self._credentials
        if credentials.auth_protocol:
            cli_capabilities.require_auth_protocol(_cli_auth_token(credentials.auth_protocol))
        if credentials.priv_protocol:
            cli_capabilities.require_priv_protocol(_cli_priv_token(credentials.priv_protocol))

    def _run(self, tool: str, oid: str) -> subprocess.CompletedProcess[str]:
        self._check_client_capabilities()
        command = [tool, *_non_secret_args(self._credentials), *self._target_args(), oid]
        with _snmp_conf_environment(self._credentials) as env:
            try:
                return subprocess.run(
                    command, capture_output=True, text=True, check=False, env=env
                )
            except FileNotFoundError as exc:
                raise WalkError(
                    f"{tool} is not on PATH; install net-snmp's command-line tools "
                    "(net-snmp-utils on RHEL) or use PysnmpBackend instead"
                ) from exc

    def get(self, oid: str) -> Row | None:
        result = self._run("snmpget", oid)
        output = result.stdout.strip()
        if result.returncode != 0:
            message = (result.stderr or output).strip()
            raise WalkError(diagnose(message))
        if _is_absent_marker(output):
            return None
        oid_token, _, value = output.partition(" ")
        return Row(_strip_leading_dot(oid_token), _normalise_cli_value(value))

    def walk(self, oid_prefix: str) -> list[Row]:
        result = self._run("snmpbulkwalk", oid_prefix)
        if result.returncode != 0:
            message = (result.stderr or result.stdout).strip()
            raise WalkError(diagnose(message))

        rows: list[Row] = []
        last_oid: str | None = None
        for line in result.stdout.splitlines():
            line = line.strip()
            if not line or _is_absent_marker(line):
                continue
            oid_token, _, value = line.partition(" ")
            row_oid = _strip_leading_dot(oid_token)
            if not is_strict_descendant(oid_prefix, row_oid):
                # decision 59: a walk past the end of the agent's tree
                # returns net-snmp's own "no more variables" text as a
                # fake data row carrying the last OID it saw, which is
                # never a descendant of a prefix with no data at all.
                continue
            if _END_OF_VIEW_MARKER in value or row_oid == last_oid:
                # decision 64: the shape the check above alone misses.
                # When the walk runs off the end of the *whole* tree
                # partway through a column that does have data, net-snmp
                # repeats the last real row's OID beside this message, and
                # that OID *is* a strict descendant of the requested
                # prefix. The message text is the primary signal; a row
                # repeating the immediately preceding OID is a second,
                # independent one, in case the exact wording ever differs.
                continue
            rows.append(Row(row_oid, _normalise_cli_value(value)))
            last_oid = row_oid
        return rows
