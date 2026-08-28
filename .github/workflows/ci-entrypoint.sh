#!/usr/bin/env bash
# Runs `make check` against the repository bind-mounted at /repo, from
# inside a plain RHEL/UBI container image with nothing preinstalled.
# This is the whole of what .github/workflows/ci.yml asks each RHEL image
# to do; reproduce a CI failure locally with:
#
#   docker run --rm \
#     -v "$(pwd)":/repo \
#     registry.access.redhat.com/ubi9/ubi:latest \
#     bash /repo/.github/workflows/ci-entrypoint.sh
#
# (swap ubi9 for ubi10 for the other image the workflow runs). This is
# ci.yml's own docker run invocation, verbatim -- the file whose job is to
# be the single source of what CI runs has to match the thing CI actually
# runs. Every package installed below was chosen by running this exact
# script against both images while building this slice, not by inspection.
#
# Runs the checks as a non-root user, deliberately: lab/lab.sh's
# snmpsim-command-responder refuses to run as root
# (snmpsim.error.SnmpsimError: "Must drop privileges to a non-privileged
# user&group"), and a container's default user is root.
#
# /repo is the reader's own bind-mounted checkout, owned by whatever uid
# the host gave it. This script never chowns that mount (decision 82): on
# a Linux host with a rootful daemon -- the platform this repository
# targets -- recursively chowning a bind mount hands the reader's entire
# working copy to another uid, and macOS Docker Desktop virtualises the
# call away, which is why an earlier version of this script survived
# unnoticed. Instead, as root, it copies /repo once into a scratch
# directory the new "ci" user owns, and every check below runs against
# that copy; /repo itself is read from, never written to, past this point.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="/home/ci/checkout"

# The stock python3/pip facts docs/09-installing-on-rhel.md publishes
# (P2) describe this image before anything below installs a package, and
# installing python3.12 can itself put a python3 symlink on PATH ahead of
# the image's own -- observed directly on ubi8, where /usr/bin/python3
# resolves to the just-installed 3.12 once python3.12 is in. Captured
# here, first, before dnf touches anything, and handed to
# verify-install-doc.sh later as a fact about this image, not re-derived
# from a filesystem this script has since changed.
STOCK_PYTHON3_VERSION="absent"
if [[ -x /usr/bin/python3 ]]; then
    STOCK_PYTHON3_VERSION="$(/usr/bin/python3 --version 2>&1 | awk '{print $2}')"
fi
STOCK_PIP_PRESENT="absent"
if [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -m pip --version >/dev/null 2>&1; then
    STOCK_PIP_PRESENT="present"
fi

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

# The pipeline's own download follows this repository's fetch standard
# (decision 55, mibs/fetch-mibs.sh) fully: separate curl's own exit status
# from the HTTP status, and name each failure differently, rather than
# trust a "successful" curl that actually saved a 404 page or a proxy
# error -- or, on a curl-level failure (DNS, a proxy refusal), fail
# silently under `set -e` inside the assignment with no message of its
# own, which an earlier version of this line did. Pinned rather than
# tracking a moving "stable" pointer, so this line installs the identical
# build every run rather than whatever happens to be current when CI
# executes.
echo "=== installing shellcheck (no RHEL package for it; static binary release), pinned ==="
ARCH="$(uname -m)"
SHELLCHECK_VERSION="v0.11.0"
SHELLCHECK_URL="https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.${ARCH}.tar.xz"
SHELLCHECK_CURL_STATUS=0
SHELLCHECK_HTTP_STATUS="$(curl -sS --max-time 30 -L -o /tmp/shellcheck.tar.xz -w '%{http_code}' "$SHELLCHECK_URL")" || SHELLCHECK_CURL_STATUS=$?
if [[ "$SHELLCHECK_CURL_STATUS" -ne 0 ]]; then
    echo "ci-entrypoint.sh: could not reach $SHELLCHECK_URL (curl exit $SHELLCHECK_CURL_STATUS) - check network connectivity" >&2
    exit 1
fi
if [[ "$SHELLCHECK_HTTP_STATUS" != "200" ]]; then
    echo "ci-entrypoint.sh: fetching shellcheck $SHELLCHECK_VERSION for $ARCH returned HTTP $SHELLCHECK_HTTP_STATUS, not 200: $SHELLCHECK_URL" >&2
    exit 1
fi
tar -C /tmp -xf /tmp/shellcheck.tar.xz
install -m 0755 "/tmp/shellcheck-${SHELLCHECK_VERSION}/shellcheck" /usr/local/bin/shellcheck

echo "=== creating a non-root user and a scratch copy of the checkout it owns ==="
useradd -m ci
mkdir -p "$WORK_DIR"
cp -a /repo/. "$WORK_DIR/"
{
    printf 'STOCK_PYTHON3_VERSION=%s\n' "$STOCK_PYTHON3_VERSION"
    printf 'STOCK_PIP_PRESENT=%s\n' "$STOCK_PIP_PRESENT"
} > "$WORK_DIR/.stock-python-facts.env"
chown -R ci:ci "$WORK_DIR"

su - ci -c "bash '$SCRIPT_DIR/as-ci.sh' '$WORK_DIR'"
