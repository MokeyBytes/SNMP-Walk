"""use-cases/interfaces/_lib.py: the one thing every Python recipe in this
directory needs before it does anything else with its own argv.

Not a recipe itself. The Python recipes in this directory otherwise call
``lib.snmpaudit`` directly rather than sharing a connect() helper the way
``use-cases/system/_recipe_lib.py`` does; this file carries the one piece
they all need before that: checking the two arguments are in this
repository's one calling convention (decision 80), CREDENTIALS_FILE AGENT,
then turning them into a backend.

``build_backend`` folds that check into the construction it always
precedes, rather than leaving it a separate call each recipe has to
remember to make on top of building its own backend: an earlier version
of this file exported ``check_arg_order`` alone, and each of the six
recipes here duplicated an identical ``build_backend`` beside its own call
to it -- six places the call could be, and was, forgotten in principle,
with no test that would have noticed (decision 91's S6 finding). Every
recipe in this directory now calls this one function instead.

Imported by every ``*.py`` recipe in this directory, after that recipe puts
its own directory on ``sys.path``.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO_ROOT))

from lib.snmpaudit.argcheck import check_arg_order
from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit.credentials import load_credentials


def build_backend(args: argparse.Namespace, prog: str):
    """Check the calling convention (decision 80, 91's shared
    ``lib.snmpaudit.argcheck``), then turn a recipe's own parsed argv
    (``credentials_file``, ``agent``, ``backend``) into a
    ``lib.snmpaudit`` backend. Raises ``SystemExit`` if the check fails;
    never returns in that case.
    """
    check_arg_order(args.credentials_file, args.agent, prog)
    creds = load_credentials(args.credentials_file)
    host, _, port_text = args.agent.rpartition(":")
    port = int(port_text)
    if args.backend == "pysnmp":
        return PysnmpBackend(host, port, creds)
    return SubprocessBackend(host, port, creds)
