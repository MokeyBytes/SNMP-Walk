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
