"""scripts/_arg_check.py: the one calling convention every entry point in
this repository takes (decision 80): CREDENTIALS_FILE AGENT, AGENT fused as
host:port. Imported by scripts/port-audit.py and scripts/inventory-audit.py;
use-cases/interfaces/_lib.py and use-cases/system/_recipe_lib.py carry the
identical rule for their own twelve recipe pairs, kept as separate copies
rather than one module shared across scripts/ and use-cases/ because
neither directory imports across that boundary today.
"""

from __future__ import annotations

import re
from pathlib import Path

_AGENT_RE = re.compile(r"^[^\s/]+:[0-9]+$")


def check_arg_order(credentials_file: str, agent: str, prog: str) -> None:
    """Raise ``SystemExit`` with a message naming what was actually wrong
    if ``credentials_file`` and ``agent`` look transposed:

    - ``credentials_file`` shaped like ``AGENT`` (host:port, no path
      separator) is the classic transposition: the two arguments were
      passed in the old, now-dead order.
    - ``agent`` naming a file that exists on disk, while not itself
      shaped like host:port, is the same transposition the other way
      round.

    A shape check, not a guarantee: this never opens ``credentials_file``
    or resolves ``agent``'s host. A ``credentials_file`` that simply does
    not exist, and is not shaped like an agent, is left to
    ``load_credentials``'s own "credentials file not found" -- that
    message is already correct for that case and this function has
    nothing to add.
    """
    if _AGENT_RE.match(credentials_file):
        raise SystemExit(
            f"{prog}: CREDENTIALS_FILE argument {credentials_file!r} looks like AGENT (host:port).\n"
            f"{prog}: arguments are transposed. Usage: {prog} CREDENTIALS_FILE AGENT"
        )
    if not _AGENT_RE.match(agent) and Path(agent).is_file():
        raise SystemExit(
            f"{prog}: AGENT argument {agent!r} names an existing file.\n"
            f"{prog}: arguments are transposed. Usage: {prog} CREDENTIALS_FILE AGENT"
        )
