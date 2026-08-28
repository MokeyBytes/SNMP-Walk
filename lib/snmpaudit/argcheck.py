"""lib/snmpaudit/argcheck.py: the one calling convention every entry point
in this repository takes (decision 80): CREDENTIALS_FILE AGENT, AGENT fused
as host:port.

One home for the Python half of this rule (decision 91), imported by
scripts/port-audit.py, scripts/inventory-audit.py, and every recipe pair
under use-cases/interfaces and use-cases/system. It used to be three
near-identical copies (scripts/_arg_check.py, use-cases/interfaces/_lib.py,
use-cases/system/_recipe_lib.py) that had already drifted by the commit
that created them: the same transposed input returned exit 1 from every
one of them, while the shell copies disagreed among themselves too (exit 1
from one, exit 2 from the other two). lib/snmp_common.sh's
``snmp_check_arg_order`` carries the shell half of the identical rule, and
tests/test_port_audit.sh drives every entry point in the repository with
the same transposed vector to prove both halves agree: one exit code, one
message shape.
"""

from __future__ import annotations

import re
import sys

_AGENT_RE = re.compile(r"^[^\s/]+:[0-9]+$")

# The exit code every entry point in this repository uses for a usage
# error (decision 91): the conventional value, and what the majority of
# the six pre-existing copies of this rule already used.
USAGE_EXIT_CODE = 2


def check_arg_order(credentials_file: str, agent: str, prog: str) -> None:
    """Raise ``SystemExit(USAGE_EXIT_CODE)``, after printing what was
    actually wrong, if ``credentials_file`` and ``agent`` look transposed:
    ``credentials_file`` shaped like ``AGENT`` (host:port, no path
    separator) is the classic transposition, the two arguments passed in
    the old, now-dead order.

    A shape check, not a guarantee: this never opens ``credentials_file``
    or resolves ``agent``'s host. It also does not flag an ``agent`` that
    merely shares a name with a file in the working directory. An earlier
    version of this rule did, on the theory that an AGENT which is not
    host:port-shaped and names an existing file must be a transposed
    CREDENTIALS_FILE; that produced false positives with no true positive
    the rule above does not already catch on its own, because a bare
    hostname is a legal AGENT (net-snmp defaults to port 161), and every
    other transposition already looks like AGENT in the CREDENTIALS_FILE
    slot, which the check above catches directly.
    """
    if _AGENT_RE.match(credentials_file):
        print(
            f"{prog}: CREDENTIALS_FILE argument {credentials_file!r} looks like AGENT (host:port).",
            file=sys.stderr,
        )
        print(
            f"{prog}: arguments are transposed. Usage: {prog} CREDENTIALS_FILE AGENT",
            file=sys.stderr,
        )
        raise SystemExit(USAGE_EXIT_CODE)
