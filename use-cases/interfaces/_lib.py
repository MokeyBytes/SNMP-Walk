"""use-cases/interfaces/_lib.py: the one thing every Python recipe in this
directory needs before it does anything else with its own argv.

Not a recipe itself. The Python recipes in this directory otherwise call
``lib.snmpaudit`` directly rather than sharing a connect() helper the way
``use-cases/system/_recipe_lib.py`` does; this file exists only for the one
piece that would otherwise be six diverging copies: checking the two
arguments are in this repository's one calling convention (decision 80),
CREDENTIALS_FILE AGENT.

Imported by every ``*.py`` recipe in this directory, after that recipe puts
its own directory on ``sys.path``.
"""

from __future__ import annotations

import re
from pathlib import Path

_AGENT_RE = re.compile(r"^[^\s/]+:[0-9]+$")


def check_arg_order(credentials_file: str, agent: str, prog: str) -> None:
    """Raise ``SystemExit`` naming what was actually wrong if
    ``credentials_file`` and ``agent`` look transposed. A copy of
    ``scripts/_arg_check.py``'s identical rule, kept separate because
    nothing under ``use-cases/`` imports across into ``scripts/``.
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
