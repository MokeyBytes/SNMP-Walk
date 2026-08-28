#!/usr/bin/env bash
# The part of ci-entrypoint.sh that runs as the unprivileged "ci" user:
# everything from here down needs no root, and lab/lab.sh's own responder
# refuses to run as root at all (see ci-entrypoint.sh for why).

set -euo pipefail

# lab/lab.sh builds its own venv with plain "python3", which on RHEL 8
# and 9 is too old (or absent) for pysnmp/snmpsim. See
# docs/09-installing-on-rhel.md, "The offline lab's venv picks up the
# wrong python3 on RHEL 8 and 9": this is the same shim documented there,
# applied here so CI hits the exact path a reader following that lesson
# would.
mkdir -p "$HOME/.local/bin"
ln -sf /usr/bin/python3.12 "$HOME/.local/bin/python3"
export PATH="$HOME/.local/bin:$PATH"

echo "=== installing ruff (no RHEL package for it either; pip has a prebuilt wheel) ==="
python3.12 -m pip install --quiet --user ruff

echo "=== a venv for the toolkit requirements, gitignored so the checkers skip it ==="
cd /repo
git config --global --add safe.directory /repo
python3.12 -m venv .venv
.venv/bin/pip install --quiet --upgrade pip
.venv/bin/pip install --quiet -r requirements.txt

export PATH="/repo/.venv/bin:$HOME/.local/bin:$PATH"

echo "=== tool versions actually in effect ==="
python3 --version
shellcheck --version | head -2
ruff --version
git --version

make check
