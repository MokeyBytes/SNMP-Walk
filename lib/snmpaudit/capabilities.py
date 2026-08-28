"""Client capability detection (decision 20; the Python counterpart of the
bash toolkit's local-client probing in lib/snmp_common.sh).

The bash toolkit asks "does the net-snmp binary on PATH offer this
algorithm?" because net-snmp's own age varies wildly by OS. The Python
equivalent question is "does the installed pysnmp expose this algorithm
constant?", because a pinned or older pysnmp release may predate a newer
auth or privacy protocol. Both refuse with a plain message naming the
unsupported algorithm, rather than letting the reader misread an
``AttributeError`` or ``ImportError`` three frames down as a credentials
problem.

Every lookup here is a runtime ``getattr`` against the *installed*
``pysnmp.hlapi.v3arch.asyncio`` module, never a hardcoded
``from pysnmp... import USM_AUTH_...``. A hardcoded import would fail at
module load with an opaque ``ImportError`` the moment one algorithm was
missing, before this module could say which one or why.
"""

from __future__ import annotations

from typing import Any

_MODULE_PATH = "pysnmp.hlapi.v3arch.asyncio"


class CapabilityError(Exception):
    """A requested auth or privacy algorithm is not available: either this
    package does not know the name, or the installed pysnmp does not
    provide the constant for it."""


# Name -> the attribute this repository looks up on pysnmp.hlapi.v3arch.asyncio.
# decision 22: the switch itself offers only MD5/SHA-1 auth and
# DES/3DES/AES-128/192/256 privacy, but this table covers what pysnmp can
# provide, since the switch is not the only agent a reader might point this
# at.
_AUTH_PROTOCOL_ATTRS: dict[str, str] = {
    "NONE": "USM_AUTH_NONE",
    "MD5": "USM_AUTH_HMAC96_MD5",
    "SHA": "USM_AUTH_HMAC96_SHA",
    "SHA1": "USM_AUTH_HMAC96_SHA",
    "SHA224": "USM_AUTH_HMAC128_SHA224",
    "SHA256": "USM_AUTH_HMAC192_SHA256",
    "SHA384": "USM_AUTH_HMAC256_SHA384",
    "SHA512": "USM_AUTH_HMAC384_SHA512",
}

_PRIV_PROTOCOL_ATTRS: dict[str, str] = {
    "NONE": "USM_PRIV_NONE",
    "DES": "USM_PRIV_CBC56_DES",
    "3DES": "USM_PRIV_CBC168_3DES",
    "AES": "USM_PRIV_CFB128_AES",
    "AES128": "USM_PRIV_CFB128_AES",
    "AES192": "USM_PRIV_CFB192_AES",
    "AES256": "USM_PRIV_CFB256_AES",
}


def _v3arch_asyncio_module() -> Any:
    try:
        import pysnmp.hlapi.v3arch.asyncio as module
    except ImportError as exc:
        raise CapabilityError(
            "pysnmp is not installed, so no auth or privacy algorithm is "
            "available. Run `pip install -r requirements.txt`, or use "
            "backends.subprocess_backend.SubprocessBackend instead, which "
            "needs no Python packages at all."
        ) from exc
    return module


def _normalise_protocol_name(name: str) -> str:
    """Both spellings this repository's credentials file may carry resolve
    to the same lookup key: pysnmp-flavoured (``SHA256``) and net-snmp's
    own, hyphenated (``SHA-256``) — decision 51. Stripping the hyphen
    before matching means the tables above only need to spell each name
    one way.
    """
    return name.strip().upper().replace("-", "")


def _resolve(name: str, table: dict[str, str], kind: str) -> Any:
    key = _normalise_protocol_name(name)
    attr_name = table.get(key)
    if attr_name is None:
        raise CapabilityError(
            f"unknown {kind} algorithm {name!r}. Supported names: "
            f"{', '.join(sorted(table))}."
        )
    module = _v3arch_asyncio_module()
    value = getattr(module, attr_name, None)
    if value is None:
        raise CapabilityError(
            f"the installed pysnmp does not provide {kind} algorithm "
            f"{name!r} (expected {_MODULE_PATH}.{attr_name}); upgrade "
            "pysnmp, or choose a different algorithm."
        )
    return value


def resolve_auth_protocol(name: str) -> Any:
    """Look up the pysnmp authProtocol object for an algorithm name such as
    ``"SHA"`` or ``"MD5"``. Raises ``CapabilityError`` if this client
    cannot provide it."""
    return _resolve(name, _AUTH_PROTOCOL_ATTRS, "authentication")


def resolve_priv_protocol(name: str) -> Any:
    """Look up the pysnmp privProtocol object for an algorithm name such as
    ``"AES128"`` or ``"DES"``. Raises ``CapabilityError`` if this client
    cannot provide it."""
    return _resolve(name, _PRIV_PROTOCOL_ATTRS, "privacy")


def supported_auth_protocols() -> list[str]:
    """Algorithm names the installed pysnmp actually provides an auth
    constant for, sorted."""
    module = _v3arch_asyncio_module()
    return sorted(
        name for name, attr in _AUTH_PROTOCOL_ATTRS.items()
        if getattr(module, attr, None) is not None
    )


def supported_priv_protocols() -> list[str]:
    """Algorithm names the installed pysnmp actually provides a privacy
    constant for, sorted."""
    module = _v3arch_asyncio_module()
    return sorted(
        name for name, attr in _PRIV_PROTOCOL_ATTRS.items()
        if getattr(module, attr, None) is not None
    )
