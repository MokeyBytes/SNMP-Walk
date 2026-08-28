#!/usr/bin/env bash
# Runs `make check` against the repository bind-mounted at /repo, from
# inside a plain RHEL/UBI container image with nothing preinstalled.
# This is the whole of what .github/workflows/ci.yml asks each RHEL image
# to do; reproduce a CI failure locally with:
#
#   docker run --rm -v "$(pwd)":/repo \
#       -v "$(pwd)/.github/workflows":/entrypoint \
#       registry.access.redhat.com/ubi9/ubi:latest \
#       bash /entrypoint/ci-entrypoint.sh
#
# (swap ubi9 for ubi10 for the other image the workflow runs). Every
# package installed below was chosen by running this exact script against
# both images while building this slice, not by inspection.
#
# Runs the checks as a non-root user, deliberately: lab/lab.sh's
# snmpsim-command-responder refuses to run as root
# (snmpsim.error.SnmpsimError: "Must drop privileges to a non-privileged
# user&group"), and a container's default user is root. The rest of this
# script runs as root only to install packages and create that user; the
# actual checks (as-ci.sh, alongside this file) run entirely as it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== installing packages ==="
dnf -y install \
    net-snmp-utils \
    python3.12 python3.12-pip \
    git-core \
    make \
    diffutils \
    tar xz gzip \
    shadow-utils \
    >/dev/null

echo "=== installing shellcheck (no RHEL package for it; static binary release) ==="
ARCH="$(uname -m)"
curl -sL "https://github.com/koalaman/shellcheck/releases/download/stable/shellcheck-stable.linux.${ARCH}.tar.xz" \
    -o /tmp/shellcheck.tar.xz
tar -C /tmp -xf /tmp/shellcheck.tar.xz
install -m 0755 /tmp/shellcheck-stable/shellcheck /usr/local/bin/shellcheck

echo "=== creating a non-root user and handing it the checkout ==="
useradd -m ci
chown -R ci:ci /repo

su - ci -c "bash '$SCRIPT_DIR/as-ci.sh'"
