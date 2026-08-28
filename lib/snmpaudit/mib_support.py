"""MIB support probing (decision 16): report an optional MIB or object as
unsupported when the agent does not implement it, rather than presenting an
empty result or fabricating a value.

No published support list is authoritative (reference/mib-support-notes.md
documents why: Cisco's own per-platform list omits CDP and VTP from the
Catalyst 9300 while including them for the 9400 in the same family). The
only reliable check is to ask the agent directly, which is what ``probe``
does: a targeted ``GET`` on one instance of the object, not a walk. A walk
of an unimplemented table also returns an empty list, but so does a walk of
an implemented table that simply has no rows yet, and those two cases must
never be reported the same way.
"""

from __future__ import annotations

from enum import Enum
from typing import Protocol

from .backends import Row


class Support(Enum):
    SUPPORTED = "supported"
    UNSUPPORTED = "unsupported"


class SupportsGet(Protocol):
    def get(self, oid: str) -> Row | None: ...


def probe(backend: SupportsGet, oid: str) -> Support:
    """Ask the agent, via ``backend``, whether it implements ``oid``.

    A ``WalkError`` (wrong credentials, no response, ...) is not caught
    here and propagates: that is a request failure, not evidence about
    what the agent implements, and reporting it as "unsupported" would be
    exactly the false negative this function exists to avoid.
    """
    row = backend.get(oid)
    return Support.SUPPORTED if row is not None else Support.UNSUPPORTED
