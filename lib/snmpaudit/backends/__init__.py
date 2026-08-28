"""Shared shapes both backends return, so a caller can swap
``PysnmpBackend`` for ``SubprocessBackend`` (decision 6) without changing
anything downstream. Neither backend imports the other.

A backend is anything with two methods:

- ``get(oid: str) -> Row | None``: a single object. ``None`` means the
  agent answered with ``noSuchObject``, ``noSuchInstance`` or
  ``endOfMibView`` for that exact OID, i.e. it does not implement that
  object, distinct from a ``WalkError``, which means the request itself
  failed (wrong credentials, no response, ...). Conflating the two is the
  bug decision 16 exists to prevent: an unreachable agent must never be
  reported the same way as an unimplemented MIB.
- ``walk(oid_prefix: str) -> list[Row]``: every instance under
  ``oid_prefix``, in the order returned.
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Row:
    """One returned object: its OID (dotted-decimal, no leading dot) and
    its value rendered as a string. Both backends normalise to this same
    shape so their output can be compared directly."""

    oid: str
    value: str


class WalkError(Exception):
    """A get or walk failed for a reason other than the requested object
    being absent: no response, wrong credentials, a PDU-level error
    status, or similar. Carries a message already run through
    errors.diagnose()."""


def render_octets(data: bytes) -> str:
    """The one rendering both backends use for an OctetString-typed value
    (decision 58): decoded ASCII text when every byte is printable,
    colon-separated lowercase hex otherwise. Neither backend's underlying
    tool agrees with the other, or with itself once MIB files are
    installed, so this repository pins its own instead of trusting either
    default: net-snmp's ``-Oqn`` renders a MAC address one way with no MIB
    loaded and another once IF-MIB is available, and pysnmp's raw
    ``str()`` on the same bytes is unreadable control characters. Called
    with the same bytes, both backends now produce the same string.
    """
    if all(32 <= byte < 127 for byte in data):
        return data.decode("ascii")
    return ":".join(f"{byte:02x}" for byte in data)


def is_strict_descendant(prefix: str, oid: str) -> bool:
    """Whether ``oid`` sits strictly beneath ``prefix`` in the OID tree:
    longer than ``prefix``, and separated from it by a ``.``, not merely
    sharing a numeric prefix (``1.3.6.1.2.1.2.2.1.20`` is not a descendant
    of ``1.3.6.1.2.1.2.2.1.2``, even though the digit string is).

    A walk must never return a row that fails this check against the OID
    it was asked to walk (decision 59): a request past the end of the
    agent's tree gets net-snmp's own "no more variables" text back as a
    fake data row, carrying the last real OID it saw, which is never a
    descendant of a prefix that has no data at all. Filtering on this
    property, rather than matching that one message string, closes the
    whole class of walk-past-the-end fabrication regardless of the exact
    wording a given tool uses for it.
    """
    prefix = prefix.strip(".")
    oid = oid.strip(".")
    return oid.startswith(prefix + ".")
