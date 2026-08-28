"""The backend that needs no Python packages at all (decision 6): it shells
out to net-snmp's own ``snmpget`` and ``snmpbulkwalk``, so it runs on a
locked-down jump box where ``pip install`` is not an option, using
whatever net-snmp the host already has.

Returns exactly the same ``backends.Row`` structures as ``PysnmpBackend``
for the same request; ``tests/test_lib_python.py`` proves the two agree
against the lab.
"""

from __future__ import annotations

import subprocess

from ..credentials import Credentials
from ..errors import diagnose
from . import Row, WalkError

_NO_SUCH_MARKERS = ("No Such Instance", "No Such Object")

# net-snmp's own -a/-x token spelling (see `snmpget --help`): plain names
# for the algorithms every net-snmp build has had for years, hyphenated
# names for the newer SHA-2 and wider-AES ones. Not exercised live in this
# repository's own tests, because the offline lab has no SNMPv3 user
# configured (it is a v1/v2c-only snmpsim fixture); see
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


def _cli_auth_token(name: str) -> str:
    key = name.strip().upper()
    if key not in _CLI_AUTH_TOKENS:
        from ..capabilities import CapabilityError

        raise CapabilityError(
            f"unknown authentication algorithm {name!r}. Supported names: "
            f"{', '.join(sorted(_CLI_AUTH_TOKENS))}."
        )
    return _CLI_AUTH_TOKENS[key]


def _cli_priv_token(name: str) -> str:
    key = name.strip().upper()
    if key not in _CLI_PRIV_TOKENS:
        from ..capabilities import CapabilityError

        raise CapabilityError(
            f"unknown privacy algorithm {name!r}. Supported names: "
            f"{', '.join(sorted(_CLI_PRIV_TOKENS))}."
        )
    return _CLI_PRIV_TOKENS[key]


def _auth_args(credentials: Credentials) -> list[str]:
    if credentials.version in ("v1", "v2c"):
        version_flag = "-v1" if credentials.version == "v1" else "-v2c"
        return [version_flag, "-c", credentials.community or ""]

    args = ["-v3", "-u", credentials.username or "", "-l", credentials.security_level]
    if credentials.auth_protocol:
        args += ["-a", _cli_auth_token(credentials.auth_protocol), "-A", credentials.auth_password or ""]
    if credentials.priv_protocol:
        args += ["-x", _cli_priv_token(credentials.priv_protocol), "-X", credentials.priv_password or ""]
    if credentials.context:
        args += ["-n", credentials.context]
    return args


def _strip_leading_dot(oid: str) -> str:
    return oid.removeprefix(".")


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
            "-Oqn",
            f"{self._host}:{self._port}",
        ]

    def _run(self, tool: str, oid: str) -> subprocess.CompletedProcess[str]:
        command = [tool, *_auth_args(self._credentials), *self._target_args(), oid]
        try:
            return subprocess.run(command, capture_output=True, text=True, check=False)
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
        return Row(_strip_leading_dot(oid_token), value)

    def walk(self, oid_prefix: str) -> list[Row]:
        result = self._run("snmpbulkwalk", oid_prefix)
        if result.returncode != 0:
            message = (result.stderr or result.stdout).strip()
            raise WalkError(diagnose(message))

        rows: list[Row] = []
        for line in result.stdout.splitlines():
            line = line.strip()
            if not line or _is_absent_marker(line):
                continue
            oid_token, _, value = line.partition(" ")
            rows.append(Row(_strip_leading_dot(oid_token), value))
        return rows
