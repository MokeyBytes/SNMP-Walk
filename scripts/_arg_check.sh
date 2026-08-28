#!/usr/bin/env bash
# scripts/_arg_check.sh: the one calling convention every entry point in
# this repository takes (decision 80): CREDENTIALS_FILE AGENT, AGENT fused
# as host:port. Sourced by scripts/port-audit.sh and
# scripts/inventory-audit.sh; use-cases/interfaces/_lib.sh and
# use-cases/system/_recipe_lib.sh carry the identical rule for their own
# twelve recipe pairs, kept as separate copies rather than one file shared
# across scripts/ and use-cases/ because nothing under either directory
# sources across that boundary today.
#
# _arg_check_order CREDENTIALS_FILE AGENT PROG: prints nothing and returns
# 0 when the two arguments are shaped the way this repository's convention
# expects. Otherwise prints one message on stderr naming what was actually
# wrong and returns 1:
#
#   - CREDENTIALS_FILE shaped like AGENT (host:port, no path separator) is
#     the classic transposition: the caller passed the two arguments in
#     the old, now-dead order.
#   - AGENT naming a file that exists on disk, while not itself shaped
#     like host:port, is the same transposition the other way round.
#
# This is a shape check, not a guarantee: it does not open
# CREDENTIALS_FILE or resolve AGENT's host. A CREDENTIALS_FILE that simply
# does not exist, and is not shaped like an agent, is left to
# snmp_load_credentials's own "credentials file not found" — that message
# is already correct for that case and this function has nothing to add.
_ARG_CHECK_AGENT_RE='^[^[:space:]/]+:[0-9]+$'

_arg_check_order() {
    local creds="$1" agent="$2" prog="$3"
    if [[ "$creds" =~ $_ARG_CHECK_AGENT_RE ]]; then
        echo "$prog: CREDENTIALS_FILE argument '$creds' looks like AGENT (host:port)." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    if [[ ! "$agent" =~ $_ARG_CHECK_AGENT_RE && -f "$agent" ]]; then
        echo "$prog: AGENT argument '$agent' names an existing file." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    return 0
}
