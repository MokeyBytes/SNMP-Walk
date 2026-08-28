"""Credentials read from a file, never a command-line argument or a literal
in source (spec: "Never leak credentials"; decision 20's bash counterpart is
lib/snmp_common.sh's own credentials file).

The file is a flat ``KEY=VALUE`` list, one setting per line. ``#`` starts a
comment only in column one; a ``#`` inside a value is kept literally,
because a value truncated at a stray ``#`` is a corrupted secret and a
comment marker that could appear mid-line would be exactly that hazard.
This matches the ``.env`` convention this repository's own ``.gitignore``
already carries (``.env`` / ``*.env`` ignored, ``*.env.example`` kept). The
file is read as data, never executed, so nothing in it can run code merely
by being loaded.

One credentials file, one format, shared by both language toolkits
(decision 51). The key names follow net-snmp's own vocabulary, since that
is what a network engineer already reads in ``snmpget --help``, and it is
what ``lib/snmp_common.sh`` (the bash toolkit) writes and reads. Nothing
has shipped against this module's own former key names (``SNMP_USERNAME``,
``SNMP_AUTH_PASSWORD``, ``SNMP_PRIV_PASSWORD``), so they are not kept on as
silent aliases (decision 62): a file still using one is refused, and the
error names the canonical replacement, rather than the key being silently
ignored or a typo passing unnoticed. Version and algorithm spellings
(``SNMP_VERSION=2c``/``v2c``, ``SHA-256``/``SHA256``) were already
reconciled between the two toolkits and are unaffected by this.

SNMPv2c file::

    SNMP_VERSION=2c
    SNMP_COMMUNITY=public

SNMPv3 authPriv file::

    SNMP_VERSION=3
    SNMP_SECURITY_LEVEL=authPriv
    SNMP_USER=auditor
    SNMP_AUTH_PROTOCOL=SHA
    SNMP_AUTH_PASSPHRASE=<passphrase>
    SNMP_PRIV_PROTOCOL=AES
    SNMP_PRIV_PASSPHRASE=<passphrase>

See docs/06-walking-with-python.md for the full field list, including the
optional ``SNMP_CONTEXT``.

The file itself must not be world-readable: a community string or
passphrase that anyone on the machine can read is not a secret. ``load_credentials``
refuses to read a file whose permissions grant "other" read access, and
refuses just as hard when the permissions cannot be determined at all,
since loading a file we cannot prove is protected is the unsafe direction
to guess in (decision 60; the same contract ``lib/snmp_common.sh`` enforces
on the bash side).
"""

from __future__ import annotations

import stat
from dataclasses import dataclass, field
from pathlib import Path

_KNOWN_VERSIONS = ("v2c", "v3")
_VERSION_ALIASES = {"2c": "v2c", "v2c": "v2c", "3": "v3", "v3": "v3"}

# The only keys this file format recognises (decision 62's canonical
# vocabulary, matching lib/snmp_common.sh exactly).
_ALLOWED_KEYS = frozenset(
    {
        "SNMP_VERSION",
        "SNMP_COMMUNITY",
        "SNMP_SECURITY_LEVEL",
        "SNMP_USER",
        "SNMP_AUTH_PROTOCOL",
        "SNMP_AUTH_PASSPHRASE",
        "SNMP_PRIV_PROTOCOL",
        "SNMP_PRIV_PASSPHRASE",
        "SNMP_CONTEXT",
    }
)

# This module's own former spellings, kept only long enough to name the
# canonical replacement in a refusal (decision 62: nothing has shipped
# against these, so they are not accepted as silent aliases).
_RENAMED_KEYS = {
    "SNMP_USERNAME": "SNMP_USER",
    "SNMP_AUTH_PASSWORD": "SNMP_AUTH_PASSPHRASE",
    "SNMP_PRIV_PASSWORD": "SNMP_PRIV_PASSPHRASE",
}

_SECURITY_LEVELS = ("noAuthNoPriv", "authNoPriv", "authPriv")

# lib/snmp_common.sh's own default when SNMP_SECURITY_LEVEL is left out of
# a v3 file (decision 62): assume the strongest level, so a file has to
# either supply every secret authPriv needs or say plainly that it wants
# less. Matching that default here, rather than picking a python-only one,
# is what keeps one file loading identically in both toolkits.
_DEFAULT_V3_SECURITY_LEVEL = "authPriv"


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
    # What the file's own SNMP_SECURITY_LEVEL said, once load_credentials
    # has validated it against the secrets present. None for a v2c file, or
    # for a Credentials built directly (as most of this module's own tests
    # do) rather than through load_credentials; the security_level property
    # below derives a value in that case instead.
    stated_security_level: str | None = None

    @property
    def security_level(self) -> str:
        """The USM security level this credential set uses.

        Read from the file's own ``SNMP_SECURITY_LEVEL`` when
        ``load_credentials`` set one (decision 62), since that is what
        controls the ``-l`` net-snmp actually receives on the bash side.
        Otherwise derived from which secrets are present, so a
        directly-built ``Credentials`` — every use in this module's own
        tests that doesn't go through ``load_credentials`` — still behaves
        sensibly, and so a claim can never be stronger than what secrets
        back it: ``load_credentials`` itself never lets a stated level
        past validation without the secrets it needs.
        """
        if self.stated_security_level is not None:
            return self.stated_security_level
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


def _reject_unknown_keys(settings: dict[str, str], file_path: Path) -> None:
    """decision 62: an unrecognised key is refused outright rather than
    silently ignored, so a typo cannot pass unnoticed. One of this
    module's own former key names gets a refusal naming its canonical
    replacement; anything else gets the full list of recognised keys.
    """
    for key in settings:
        if key in _ALLOWED_KEYS:
            continue
        if key in _RENAMED_KEYS:
            raise CredentialsError(
                f"{file_path}: {key} is not a recognised key. This "
                f"repository's shared credentials format (decision 51) "
                f"calls it {_RENAMED_KEYS[key]}; update the file to use "
                f"that name instead."
            )
        raise CredentialsError(
            f"{file_path}: unknown credentials key {key!r}. Recognised "
            f"keys: {', '.join(sorted(_ALLOWED_KEYS))}."
        )


def _refuse_unless_protected(file_path: Path) -> None:
    """Fail closed (decision 60): refuse to read a credentials file that is
    world-readable, and refuse just as hard when its permissions cannot be
    determined at all. Loading a file this process cannot prove is
    protected is the unsafe direction to guess in.
    """
    try:
        mode = file_path.stat().st_mode
    except OSError as exc:
        raise CredentialsError(
            f"cannot determine the permissions of {file_path}: {exc}. Refusing to "
            "read it: a credentials file whose protection cannot be confirmed is "
            "treated as unprotected."
        ) from exc
    if mode & stat.S_IROTH:
        raise CredentialsError(
            f"refusing to read {file_path}: it is world-readable "
            f"(mode {stat.S_IMODE(mode):o}). A community string or passphrase in "
            f"this file is a secret; anyone else on this machine can read it. "
            f"Fix it with: chmod o-r {file_path}"
        )


def load_credentials(path: str | Path) -> Credentials:
    """Read and validate a credentials file, returning a ``Credentials``.

    Raises ``CredentialsError`` with a plain-English reason for anything
    that would otherwise fail later, and more confusingly, against the
    agent: a missing file, a world-readable file, an unrecognised key, an
    unknown version, a v3 file with no username, or a stated security
    level that the file's own secrets don't back up.
    """
    file_path = Path(path)
    if not file_path.exists():
        raise CredentialsError(f"credentials file not found: {file_path}")
    _refuse_unless_protected(file_path)
    try:
        text = file_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise CredentialsError(f"cannot read credentials file {file_path}: {exc}") from exc

    settings = _parse_lines(text)
    _reject_unknown_keys(settings, file_path)

    raw_version = settings.get("SNMP_VERSION", "").strip().lower()
    version = _VERSION_ALIASES.get(raw_version)
    if version is None:
        raise CredentialsError(
            f"{file_path}: SNMP_VERSION must be one of {sorted(_VERSION_ALIASES)} "
            f"(SNMPv1 is out of scope for this repository; decision 5), "
            f"got {settings.get('SNMP_VERSION', '')!r}"
        )

    creds = Credentials(
        version=version,
        community=settings.get("SNMP_COMMUNITY") or None,
        username=settings.get("SNMP_USER") or None,
        auth_protocol=settings.get("SNMP_AUTH_PROTOCOL") or None,
        auth_password=settings.get("SNMP_AUTH_PASSPHRASE") or None,
        priv_protocol=settings.get("SNMP_PRIV_PROTOCOL") or None,
        priv_password=settings.get("SNMP_PRIV_PASSPHRASE") or None,
        context=settings.get("SNMP_CONTEXT", ""),
    )

    if version == "v2c":
        if not creds.community:
            raise CredentialsError(
                f"{file_path}: SNMP_VERSION={raw_version} needs SNMP_COMMUNITY"
            )
        return creds

    # v3
    if not creds.username:
        raise CredentialsError(f"{file_path}: SNMP_VERSION=v3 needs SNMP_USER")

    if bool(creds.auth_protocol) != bool(creds.auth_password):
        raise CredentialsError(
            f"{file_path}: SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSPHRASE must both "
            "be set, or both left out"
        )
    if bool(creds.priv_protocol) != bool(creds.priv_password):
        raise CredentialsError(
            f"{file_path}: SNMP_PRIV_PROTOCOL and SNMP_PRIV_PASSPHRASE must both "
            "be set, or both left out"
        )
    if creds.priv_protocol and not creds.auth_protocol:
        raise CredentialsError(
            f"{file_path}: privacy without authentication is not a real USM "
            "security level; set SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSPHRASE too, "
            "or drop the priv settings"
        )

    # decision 62: read SNMP_SECURITY_LEVEL rather than only deriving it,
    # and validate it against what the secrets actually provide — the same
    # check lib/snmp_common.sh's own snmp_build_args performs before it
    # will build a working -l for the client, so a file that passes this
    # check on one toolkit passes it on the other.
    raw_level = settings.get("SNMP_SECURITY_LEVEL", "").strip()
    if raw_level:
        if raw_level not in _SECURITY_LEVELS:
            raise CredentialsError(
                f"{file_path}: SNMP_SECURITY_LEVEL must be one of "
                f"{', '.join(_SECURITY_LEVELS)}, got {raw_level!r}"
            )
        stated_level = raw_level
    else:
        stated_level = _DEFAULT_V3_SECURITY_LEVEL

    if stated_level in ("authNoPriv", "authPriv") and not (
        creds.auth_protocol and creds.auth_password
    ):
        raise CredentialsError(
            f"{file_path}: SNMP_SECURITY_LEVEL={stated_level} needs "
            "SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSPHRASE"
        )
    if stated_level == "authPriv" and not (creds.priv_protocol and creds.priv_password):
        raise CredentialsError(
            f"{file_path}: SNMP_SECURITY_LEVEL={stated_level} needs "
            "SNMP_PRIV_PROTOCOL and SNMP_PRIV_PASSPHRASE"
        )

    creds.stated_security_level = stated_level
    return creds
