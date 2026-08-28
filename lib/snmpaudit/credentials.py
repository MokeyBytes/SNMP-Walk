"""Credentials read from a file, never a command-line argument or a literal
in source (spec: "Never leak credentials"; decision 20's bash counterpart is
lib/snmp_common.sh's own credentials file).

The file is a flat ``KEY=VALUE`` list, one setting per line, ``#`` starting
a comment, matching the ``.env`` convention this repository's own
.gitignore already carries (``.env`` / ``*.env`` ignored, ``*.env.example``
kept). It is read as data, never executed, so nothing in it can run code
merely by being loaded.

SNMPv2c file::

    SNMP_VERSION=v2c
    SNMP_COMMUNITY=public

SNMPv3 authPriv file::

    SNMP_VERSION=v3
    SNMP_USERNAME=auditor
    SNMP_AUTH_PROTOCOL=SHA
    SNMP_AUTH_PASSWORD=<passphrase>
    SNMP_PRIV_PROTOCOL=AES128
    SNMP_PRIV_PASSWORD=<passphrase>

See docs/06-walking-with-python.md for the full field list, including the
optional ``SNMP_CONTEXT``.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

_KNOWN_VERSIONS = ("v1", "v2c", "v3")


class CredentialsError(Exception):
    """The credentials file is missing, unreadable, or does not describe a
    usable set of credentials."""


@dataclass
class Credentials:
    """One set of SNMP credentials, however they will be used.

    ``__repr__`` is overridden deliberately: this object is the kind of
    thing that ends up in a log line or a debugger's stack trace by
    accident, and a community string or SNMPv3 passphrase must never be
    the thing that leaks when that happens.
    """

    version: str
    community: str | None = None
    username: str | None = None
    auth_protocol: str | None = None
    auth_password: str | None = None
    priv_protocol: str | None = None
    priv_password: str | None = None
    context: str = field(default="")

    @property
    def security_level(self) -> str:
        """The USM security level implied by which secrets are set.

        Not read from the file directly: it is derived, so a credentials
        file can never claim ``authPriv`` while leaving out a passphrase.
        """
        if self.priv_protocol and self.priv_password:
            return "authPriv"
        if self.auth_protocol and self.auth_password:
            return "authNoPriv"
        return "noAuthNoPriv"

    def __repr__(self) -> str:
        parts = [f"version={self.version!r}"]
        if self.community is not None:
            parts.append("community=<redacted>")
        if self.username is not None:
            parts.append(f"username={self.username!r}")
        if self.auth_protocol is not None:
            parts.append(f"auth_protocol={self.auth_protocol!r}")
        if self.auth_password is not None:
            parts.append("auth_password=<redacted>")
        if self.priv_protocol is not None:
            parts.append(f"priv_protocol={self.priv_protocol!r}")
        if self.priv_password is not None:
            parts.append("priv_password=<redacted>")
        if self.context:
            parts.append(f"context={self.context!r}")
        return f"Credentials({', '.join(parts)})"


def _parse_lines(text: str) -> dict[str, str]:
    settings: dict[str, str] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise CredentialsError(
                f"credentials file line is not KEY=VALUE: {raw_line!r}"
            )
        key, _, value = line.partition("=")
        settings[key.strip().upper()] = value.strip()
    return settings


def load_credentials(path: str | Path) -> Credentials:
    """Read and validate a credentials file, returning a ``Credentials``.

    Raises ``CredentialsError`` with a plain-English reason for anything
    that would otherwise fail later, and more confusingly, against the
    agent: a missing file, an unknown version, a v3 file with no username,
    or privacy configured without authentication, which USM has no
    security level for at all.
    """
    file_path = Path(path)
    try:
        text = file_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise CredentialsError(f"cannot read credentials file {file_path}: {exc}") from exc

    settings = _parse_lines(text)

    version = settings.get("SNMP_VERSION", "").strip().lower()
    if version not in _KNOWN_VERSIONS:
        raise CredentialsError(
            f"{file_path}: SNMP_VERSION must be one of {_KNOWN_VERSIONS}, "
            f"got {settings.get('SNMP_VERSION', '')!r}"
        )

    creds = Credentials(
        version=version,
        community=settings.get("SNMP_COMMUNITY") or None,
        username=settings.get("SNMP_USERNAME") or None,
        auth_protocol=settings.get("SNMP_AUTH_PROTOCOL") or None,
        auth_password=settings.get("SNMP_AUTH_PASSWORD") or None,
        priv_protocol=settings.get("SNMP_PRIV_PROTOCOL") or None,
        priv_password=settings.get("SNMP_PRIV_PASSWORD") or None,
        context=settings.get("SNMP_CONTEXT", ""),
    )

    if version in ("v1", "v2c"):
        if not creds.community:
            raise CredentialsError(
                f"{file_path}: SNMP_VERSION={version} needs SNMP_COMMUNITY"
            )
        return creds

    # v3
    if not creds.username:
        raise CredentialsError(f"{file_path}: SNMP_VERSION=v3 needs SNMP_USERNAME")

    if bool(creds.auth_protocol) != bool(creds.auth_password):
        raise CredentialsError(
            f"{file_path}: SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSWORD must both "
            "be set, or both left out"
        )
    if bool(creds.priv_protocol) != bool(creds.priv_password):
        raise CredentialsError(
            f"{file_path}: SNMP_PRIV_PROTOCOL and SNMP_PRIV_PASSWORD must both "
            "be set, or both left out"
        )
    if creds.priv_protocol and not creds.auth_protocol:
        raise CredentialsError(
            f"{file_path}: privacy without authentication is not a real USM "
            "security level; set SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSWORD too, "
            "or drop the priv settings"
        )

    return creds
