#!/usr/bin/env bash
# The part of ci-entrypoint.sh that runs as the unprivileged "ci" user,
# against the scratch copy of the checkout ci-entrypoint.sh made it the
# owner of (decision 82: /repo itself, the reader's own bind mount, is
# never chowned or written to). Everything from here down needs no root,
# and lab/lab.sh's own responder refuses to run as root at all (see
# ci-entrypoint.sh for why).
#
# Usage: as-ci.sh WORK_DIR

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${1:?usage: as-ci.sh WORK_DIR}"

# lab/lab.sh builds its own venv with plain "python3", which on RHEL 8
# and 9 is too old (or absent) for pysnmp/snmpsim. See
# docs/09-installing-on-rhel.md, "The offline lab's venv picks up the
# wrong python3 on RHEL 8 and 9": this is the same shim documented there,
# applied here so CI hits the exact path a reader following that lesson
# would.
mkdir -p "$HOME/.local/bin"
ln -sf /usr/bin/python3.12 "$HOME/.local/bin/python3"
export PATH="$HOME/.local/bin:$PATH"

# Pinned rather than tracking whatever PyPI resolves as latest on the
# day the job runs, the same reasoning ci-entrypoint.sh gives for its
# SHELLCHECK_VERSION pin (decision 55): ruff's rule set changes between
# releases, so an unpinned install can redden this repository without a
# single line of its own code changing, which is exactly what happened
# when ruff 0.16.5 replaced the 0.16.4 this pin now fixes in place.
# CONTRIBUTING.md quotes this same version for a developer's own machine.
echo "=== installing ruff (no RHEL package for it either; pip has a prebuilt wheel), pinned ==="
RUFF_VERSION="0.16.5"
python3.12 -m pip install --quiet --user "ruff==${RUFF_VERSION}"

echo "=== a venv for the toolkit requirements, gitignored so the checkers skip it ==="
cd "$WORK_DIR"
git config --global --add safe.directory "$WORK_DIR"
python3.12 -m venv .venv
.venv/bin/pip install --quiet --upgrade pip
.venv/bin/pip install --quiet -r requirements.txt

export PATH="$WORK_DIR/.venv/bin:$HOME/.local/bin:$PATH"

echo "=== tool versions actually in effect ==="
python3 --version
shellcheck --version | head -2
ruff --version
git --version

# P2 (this slice's review round): docs/09-installing-on-rhel.md publishes
# per-release facts -- net-snmp versions, stock python3/pip, the -a/-x
# algorithm lists, pinned package versions -- as transcription, protected
# by nothing. Every one of them checkable from inside this image is
# checked against this image, the same way tests/test_mibs.sh already
# checks that document's MIB-file count.
echo "=== verifying docs/09-installing-on-rhel.md's own facts against this image ==="
bash "$SCRIPT_DIR/verify-install-doc.sh" "$WORK_DIR"

make check
