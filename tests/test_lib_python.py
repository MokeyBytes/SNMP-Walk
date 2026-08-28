#!/usr/bin/env python3
"""Exercises lib/snmpaudit against the offline lab, plus pure-logic unit tests
that need no network at all.

Four capabilities, mirroring the bash toolkit (docs/06, decisions 6, 16, 20):

1. Credentials loaded from a file, never a literal or the command line, and
   never echoed back by ``repr()``. The file must not be world-readable
   (decision 60), and a ``#`` inside a value must never truncate it.
2. Capability detection: an auth/priv algorithm name this client cannot
   provide raises a clear error rather than an opaque one.
3. MIB support probing: an object the agent does not implement is reported
   unsupported, never silently empty (decision 16) — and a request failure
   (wrong credentials, no response) must never be reported the same way,
   whether the caller asks through ``get()`` or through ``probe()``
   directly.
4. Error translation: a failure from either backend maps to a diagnosis a
   reader can act on.

Plus the thing that makes the package usable on a locked-down host: a
subprocess backend that shells out to net-snmp, agreeing with the pysnmp
backend on the same request against the lab, across every SMI type this
repository walks (decision 58), and never putting a secret in the
subprocess's argument list (decision 57).

Requires ``lab/lab.sh up`` to already be running against LAB_HOST:LAB_PORT
before the network-touching tests run (mirrors tests/test_lib_bash.sh; this
file does not start or stop the lab itself, since several later slices will
need it running concurrently); override the host/port with the ``LAB_HOST``
and ``LAB_PORT`` environment variables (decision 54), matching
``lab/lab.sh``'s own defaults when unset.

Decision 77: pysnmp is a genuinely optional dependency, so its absence is a
loud skip-and-pass, never a reason to fail this suite (matching
tests/test_use_cases_interfaces.sh and tests/test_inventory_audit.sh).
Decision 34: the lab being unreachable is different — nearly every
network-touching class here depends on it — so a fresh clone with no lab
still exits non-zero and names what did not run, before a single test
executes, rather than reporting success having silently skipped what
actually proves this slice works. Set ``SNMPAUDIT_ALLOW_UNVERIFIED=1`` to
run anyway (for example, to exercise only the pure-logic tests with no lab
running); the same message still prints, so the gap is visible rather than
silent.

Uses unittest, not pytest (decision 26), so it runs on a stock host.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
from typing import ClassVar

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

from lib.snmpaudit import cli_capabilities, errors
from lib.snmpaudit.backends import Row, WalkError, is_strict_descendant, render_octets
from lib.snmpaudit.backends.subprocess_backend import (
    SubprocessBackend,
    _cli_auth_token,
    _cli_priv_token,
    _conf_directive_lines,
    _non_secret_args,
    _normalise_cli_value,
)
from lib.snmpaudit.credentials import (
    Credentials,
    CredentialsError,
    load_credentials,
)
from lib.snmpaudit.mib_support import Support, probe

try:
    import pysnmp  # noqa: F401

    from lib.snmpaudit import capabilities

    PYSNMP_AVAILABLE = True
except ImportError:
    PYSNMP_AVAILABLE = False

LAB_HOST = os.environ.get("LAB_HOST", "127.0.0.1")
LAB_PORT = int(os.environ.get("LAB_PORT", "11161"))

# Numeric OIDs this test walks, gets, or probes. Every one is a cited row in
# reference/oids.csv; this file introduces none of its own.
OID_IF_DESCR = "1.3.6.1.2.1.2.2.1.2"
OID_SYS_DESCR_0 = "1.3.6.1.2.1.1.1.0"
OID_SYS_OBJECT_ID_0 = "1.3.6.1.2.1.1.2.0"
OID_SYS_UPTIME_0 = "1.3.6.1.2.1.1.3.0"
OID_IF_PHYS_ADDRESS_1 = "1.3.6.1.2.1.2.2.1.6.1"
OID_IF_ADMIN_STATUS_1 = "1.3.6.1.2.1.2.2.1.7.1"
OID_ENT_PHYSICAL_SERIAL_NUM_EMPTY = "1.3.6.1.2.1.47.1.1.1.1.11.1"
OID_ENT_PHYSICAL_SERIAL_NUM_SET = "1.3.6.1.2.1.47.1.1.1.1.11.1000"
# entPhysicalHardwareRev.1001 (cited, reference/oids.csv): a printable
# string, "A0", that also happens to satisfy the hex-octet-pair pattern,
# distinct from every other SMI-type case already sampled (decision 65).
OID_ENT_PHYSICAL_HARDWARE_REV_1001 = "1.3.6.1.2.1.47.1.1.1.1.8.1001"
# cswSwitchMacAddress (cited, reference/oids.csv): the lexicographically
# last populated column in the whole fixture, with real instances .1000
# and .2000 only. Walking the column itself, rather than an instance past
# its end, is where decision 64's defect lives: net-snmp repeats .2000,
# the last real row, alongside its own end-of-view message once the walk
# runs off the end of the whole tree, and that OID *is* a strict
# descendant of this prefix.
OID_CSW_SWITCH_MAC_ADDRESS = "1.3.6.1.4.1.9.9.500.1.2.1.1.7"
# A prefix with no data anywhere at or beneath it in the whole fixture:
# cswSwitchMacAddress (cited, reference/oids.csv) is the lexicographically
# last populated column in the fixture, with instances .1000 and .2000
# only, so an instance number past those is past the end of the fixture's
# whole tree, not merely an unimplemented object (decision 59).
OID_PAST_END_OF_TREE = "1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999"
# CISCO-ENTITY-SENSOR-MIB::entSensorThresholdSeverity: cited in the table
# (reference/oids.csv) but never emitted by lab/tools/generate_fixture.py,
# so the lab genuinely does not implement it. A real object this repository
# is allowed to print, deliberately unanswered, is the honest way to prove
# "reported unsupported" without inventing an OID (decision 16).
OID_ENT_SENSOR_THRESHOLD_SEVERITY = "1.3.6.1.4.1.9.9.91.1.2.1.1.2.1.1"


def lab_is_reachable() -> bool:
    try:
        result = subprocess.run(
            [
                "snmpget", "-v2c", "-c", "public", "-t", "1", "-r", "0",
                f"{LAB_HOST}:{LAB_PORT}", OID_SYS_DESCR_0,
            ],
            capture_output=True, timeout=5, check=False,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


LAB_UP = lab_is_reachable()

_ALLOW_UNVERIFIED_ENV_VAR = "SNMPAUDIT_ALLOW_UNVERIFIED"


def _fresh_clone_gate() -> None:
    """Two different kinds of "missing", handled two different ways
    (decision 77).

    pysnmp is a genuinely optional dependency: most of this suite runs
    without it, through the subprocess backend, so its absence is a loud
    skip-and-pass naming every class that will not run
    (@unittest.skipUnless already reports each one individually; this is
    the single summary line printed before any of them do) — never a
    reason to fail the whole suite. This is the behaviour
    tests/test_use_cases_interfaces.sh already had for the same
    situation, and tests/test_inventory_audit.sh now matches it too.

    The lab being unreachable is a different kind of missing: nearly
    every network-touching class in this file depends on it, so a run
    with no lab is close to examining nothing at all. That still fails
    loudly by default (decision 34's principle: a fresh clone must not
    report success having silently skipped what actually proves this
    slice works), unless SNMPAUDIT_ALLOW_UNVERIFIED=1 says the gap is
    deliberate.
    """
    if not PYSNMP_AVAILABLE:
        print(
            "UNVERIFIED: pysnmp is not installed (pip install -r "
            "requirements.txt). The following will not run: "
            "CapabilityDetectionTests, PysnmpBackendAgainstLabTests, "
            "BothBackendsAgreeTests, BothBackendsAgreeAcrossSmiTypesTests, "
            "DeadApiReproductionTests, and pysnmp's own ErrorTranslationTests "
            "cases."
        )

    if LAB_UP:
        return

    lines = [
        "UNVERIFIED — the following will not run:",
        (
            f"  - the lab is not reachable on {LAB_HOST}:{LAB_PORT} (run "
            "lab/lab.sh up first, or set LAB_HOST/LAB_PORT): "
            "SubprocessBackendAgainstLabTests, PysnmpBackendAgainstLabTests, "
            "BothBackendsAgreeTests, and BothBackendsAgreeAcrossSmiTypesTests "
            "will not run."
        ),
    ]
    if os.environ.get(_ALLOW_UNVERIFIED_ENV_VAR) == "1":
        print("\n".join(lines))
        print(
            f"{_ALLOW_UNVERIFIED_ENV_VAR}=1 is set: continuing anyway. The exit "
            "status below reflects only the tests that actually ran."
        )
        return

    print("\n".join(lines), file=sys.stderr)
    print(
        f"Set {_ALLOW_UNVERIFIED_ENV_VAR}=1 to run anyway (same message, but the "
        "exit status will then reflect only the tests that ran).",
        file=sys.stderr,
    )
    sys.exit(1)


# Runs at import time, not only under __main__, so it fires the same way
# whether this file is executed directly or through
# `python -m unittest tests.test_lib_python` (decision 34's own
# reproduction used the latter).
_fresh_clone_gate()


def write_credentials_file(text: str, mode: int = 0o600) -> Path:
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".env", delete=False, prefix="snmpaudit-creds-"
    ) as handle:
        handle.write(text)
    path = Path(handle.name)
    path.chmod(mode)
    return path


def install_fake_snmp_tool(bin_dir: Path, name: str, log_path: Path) -> None:
    """A stand-in for snmpget/snmpbulkwalk that logs its own invocation and
    always "succeeds", used to prove a tool was, or was not, actually
    invoked, without touching the real net-snmp binaries or the network.
    Deliberately does not implement --help: a capability check that ever
    ran this instead of the real snmpwalk would see unparseable output and
    fail closed, which is the behaviour under test in some of the cases
    that use this, not a bug in the fake tool.
    """
    script = bin_dir / name
    script.write_text(
        "#!/bin/sh\n"
        f'printf \'%s\\n\' "$*" >> "{log_path}"\n'
        'printf \'.1.3.6.1.2.1.1.1.0 fake\\n\'\n'
        "exit 0\n"
    )
    script.chmod(0o700)


class CredentialsFileTests(unittest.TestCase):
    """Capability 1: credentials come from a file, never a literal or argv."""

    def test_loads_v2c_credentials_from_a_file(self):
        path = write_credentials_file(
            "SNMP_VERSION=v2c\nSNMP_COMMUNITY=public\n"
        )
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.version, "v2c")
        self.assertEqual(creds.community, "public")
        self.assertEqual(creds.security_level, "noAuthNoPriv")

    def test_loads_v2c_credentials_using_net_snmps_own_spelling(self):
        # decision 51: one credentials file, one format, shared by both
        # toolkits. lib/snmp_common.sh (bash) writes SNMP_VERSION=2c, not
        # v2c; this loader must accept both.
        path = write_credentials_file("SNMP_VERSION=2c\nSNMP_COMMUNITY=public\n")
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.version, "v2c")

    def test_rejects_snmp_v1(self):
        # decision 5: this repository never speaks SNMPv1.
        path = write_credentials_file("SNMP_VERSION=1\nSNMP_COMMUNITY=public\n")
        try:
            with self.assertRaises(CredentialsError):
                load_credentials(path)
        finally:
            path.unlink()

    def test_loads_v3_authpriv_credentials_from_a_file(self):
        # decision 62: SNMP_USER, SNMP_AUTH_PASSPHRASE and SNMP_PRIV_PASSPHRASE
        # are the canonical key names lib/snmp_common.sh (bash) already reads;
        # SNMP_SECURITY_LEVEL is omitted here on purpose, to prove it defaults
        # to authPriv, exactly as the bash toolkit's own default does.
        path = write_credentials_file(
            "# comment lines and blank lines are ignored\n"
            "SNMP_VERSION=v3\n"
            "SNMP_USER=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSPHRASE=correcthorsebattery\n"
            "SNMP_PRIV_PROTOCOL=AES128\n"
            "SNMP_PRIV_PASSPHRASE=staplecorrecthorse\n"
        )
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.version, "v3")
        self.assertEqual(creds.username, "auditor")
        self.assertEqual(creds.auth_protocol, "SHA")
        self.assertEqual(creds.priv_protocol, "AES128")
        self.assertEqual(creds.security_level, "authPriv")

    def test_loads_v3_authnopriv_credentials_with_an_explicit_security_level(self):
        # decision 62: SNMP_SECURITY_LEVEL is read, not only derived, and an
        # explicit authNoPriv backed by matching secrets is accepted.
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_SECURITY_LEVEL=authNoPriv\n"
            "SNMP_USER=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSPHRASE=correcthorsebattery\n"
        )
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.security_level, "authNoPriv")

    def test_security_level_claiming_more_than_its_secrets_provide_is_refused(self):
        # decision 62's contradiction case: the file says authPriv but never
        # sets a privacy passphrase. Refused, not silently downgraded.
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_SECURITY_LEVEL=authPriv\n"
            "SNMP_USER=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSPHRASE=correcthorsebattery\n"
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            self.assertIn("SNMP_PRIV_PROTOCOL", str(ctx.exception))
            self.assertIn("SNMP_PRIV_PASSPHRASE", str(ctx.exception))
        finally:
            path.unlink()

    def test_security_level_defaults_to_authpriv_when_the_key_is_absent(self):
        # Matches lib/snmp_common.sh's own default (decision 62): a v3 file
        # with no SNMP_SECURITY_LEVEL and only auth secrets is refused for
        # the same reason the explicit-authPriv case above is, not silently
        # accepted as authNoPriv.
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_USER=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSPHRASE=correcthorsebattery\n"
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            self.assertIn("SNMP_PRIV_PROTOCOL", str(ctx.exception))
        finally:
            path.unlink()

    def test_an_invalid_security_level_value_is_refused(self):
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_SECURITY_LEVEL=superSecure\n"
            "SNMP_USER=auditor\n"
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            self.assertIn("superSecure", str(ctx.exception))
        finally:
            path.unlink()

    def test_the_old_python_only_key_names_are_refused_naming_the_canonical_one(self):
        # decision 62: nothing has shipped yet, so this module's own former
        # spellings are not kept on as silent aliases. A file still using one
        # is refused, and the error names the canonical replacement rather
        # than the key just being ignored.
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_USERNAME=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSWORD=correcthorsebattery\n"
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            message = str(ctx.exception)
            self.assertIn("SNMP_USERNAME", message)
            self.assertIn("SNMP_USER", message)
        finally:
            path.unlink()

    def test_an_unrecognised_key_is_refused_rather_than_silently_ignored(self):
        path = write_credentials_file(
            "SNMP_VERSION=v2c\nSNMP_COMMUNITY=public\nSNMP_TYPO=oops\n"
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            self.assertIn("SNMP_TYPO", str(ctx.exception))
        finally:
            path.unlink()

    def test_loads_snmp_context_from_a_file(self):
        path = write_credentials_file(
            "SNMP_VERSION=v2c\nSNMP_COMMUNITY=public\nSNMP_CONTEXT=vlan100\n"
        )
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.context, "vlan100")

    def test_keys_are_case_insensitive(self):
        path = write_credentials_file("snmp_version=v2c\nsnmp_community=public\n")
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.version, "v2c")
        self.assertEqual(creds.community, "public")

    def test_a_hash_inside_a_value_is_kept_not_truncated(self):
        # A '#' only starts a comment in column one; one embedded in a
        # value must never silently shorten a secret.
        path = write_credentials_file("SNMP_VERSION=v2c\nSNMP_COMMUNITY=sec#ret\n")
        try:
            creds = load_credentials(path)
        finally:
            path.unlink()
        self.assertEqual(creds.community, "sec#ret")

    def test_missing_file_raises_credentials_error(self):
        with self.assertRaises(CredentialsError):
            load_credentials(REPO_ROOT / "does-not-exist.env")

    def test_v3_without_username_raises_credentials_error(self):
        path = write_credentials_file("SNMP_VERSION=v3\n")
        try:
            with self.assertRaises(CredentialsError):
                load_credentials(path)
        finally:
            path.unlink()

    def test_v3_priv_without_auth_raises_credentials_error(self):
        # USM has no such security level: privacy without authentication
        # is not a real SNMPv3 combination.
        path = write_credentials_file(
            "SNMP_VERSION=v3\n"
            "SNMP_USER=auditor\n"
            "SNMP_PRIV_PROTOCOL=AES128\n"
            "SNMP_PRIV_PASSPHRASE=staplecorrecthorse\n"
        )
        try:
            with self.assertRaises(CredentialsError):
                load_credentials(path)
        finally:
            path.unlink()

    def test_v2c_without_community_raises_credentials_error(self):
        path = write_credentials_file("SNMP_VERSION=v2c\n")
        try:
            with self.assertRaises(CredentialsError):
                load_credentials(path)
        finally:
            path.unlink()

    def test_world_readable_credentials_file_is_refused(self):
        path = write_credentials_file(
            "SNMP_VERSION=v2c\nSNMP_COMMUNITY=public\n", mode=0o644
        )
        try:
            with self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            self.assertIn("world-readable", str(ctx.exception))
        finally:
            path.unlink()

    def test_permissions_that_cannot_be_determined_fail_closed(self):
        # decision 60: undetermined is treated the same as world-readable,
        # not the same as safe. load_credentials checks existence before
        # permissions, so Path.stat can't simply be made to always raise:
        # on Python 3.13+, Path.exists() calls os.path.exists() directly
        # and never touches Path.stat at all, but on 3.12 it still calls
        # self.stat(follow_symlinks=...) internally, and a blanket mock
        # breaks that existence check instead of reaching the permission
        # check this test means to exercise. follow_symlinks is exists()'s
        # own tell: the production permission check
        # (_refuse_unless_protected) calls file_path.stat() with no
        # arguments, so only that call, on both Python versions, is made
        # to fail.
        path = write_credentials_file("SNMP_VERSION=v2c\nSNMP_COMMUNITY=public\n")

        def _stat_side_effect(*args, **kwargs):
            if "follow_symlinks" in kwargs:
                return os.stat(path)
            raise OSError("boom")

        try:
            with unittest.mock.patch(
                "lib.snmpaudit.credentials.Path.stat", side_effect=_stat_side_effect
            ), self.assertRaises(CredentialsError) as ctx:
                load_credentials(path)
            # Asserts the mechanism (decision 60's own fail-closed
            # reasoning), not merely the exception type: if the
            # production existence/permission check is ever rewritten
            # around a bare stat() that raises for an unrelated reason
            # (a genuinely missing file, say), this must not go green
            # off that different CredentialsError instead of the one
            # this test means to exercise.
            self.assertIn(
                "cannot determine the permissions", str(ctx.exception)
            )
        finally:
            path.unlink()

    def test_repr_never_reveals_the_community_or_passphrases(self):
        creds = Credentials(
            version="v3",
            username="auditor",
            auth_protocol="SHA",
            auth_password="correcthorsebattery",
            priv_protocol="AES128",
            priv_password="staplecorrecthorse",
        )
        rendered = repr(creds)
        self.assertNotIn("correcthorsebattery", rendered)
        self.assertNotIn("staplecorrecthorse", rendered)
        # the username is not a secret and is useful in a log line
        self.assertIn("auditor", rendered)

        v2c_creds = Credentials(version="v2c", community="public")
        self.assertNotIn("public", repr(v2c_creds))


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
class CapabilityDetectionTests(unittest.TestCase):
    """Capability 2: refuse an unsupported algorithm with a clear message,
    rather than an AttributeError or ImportError deep in a call stack."""

    def test_resolves_a_supported_auth_protocol(self):
        value = capabilities.resolve_auth_protocol("SHA")
        self.assertIsNotNone(value)

    def test_resolves_a_supported_priv_protocol(self):
        value = capabilities.resolve_priv_protocol("AES128")
        self.assertIsNotNone(value)

    def test_resolves_net_snmps_hyphenated_spelling_too(self):
        # decision 51: SHA256 (this module's own spelling) and SHA-256
        # (net-snmp's) must resolve to the same algorithm.
        self.assertEqual(
            capabilities.resolve_auth_protocol("SHA256"),
            capabilities.resolve_auth_protocol("SHA-256"),
        )
        self.assertEqual(
            capabilities.resolve_priv_protocol("AES192"),
            capabilities.resolve_priv_protocol("AES-192"),
        )

    def test_unknown_auth_protocol_name_raises_capability_error(self):
        with self.assertRaises(capabilities.CapabilityError) as ctx:
            capabilities.resolve_auth_protocol("SHA3")
        self.assertIn("SHA3", str(ctx.exception))

    def test_unknown_priv_protocol_name_raises_capability_error(self):
        with self.assertRaises(capabilities.CapabilityError) as ctx:
            capabilities.resolve_priv_protocol("BLOWFISH")
        self.assertIn("BLOWFISH", str(ctx.exception))

    def test_algorithm_missing_from_the_installed_pysnmp_is_refused_cleanly(self):
        # Simulate an older pysnmp build that lacks a newer algorithm
        # constant, without needing to actually install one. Proves the
        # lookup is a runtime getattr, not a hardcoded import: deleting the
        # attribute must produce a CapabilityError, not an AttributeError.
        import pysnmp.hlapi.v3arch.asyncio as v3arch_asyncio

        real_value = v3arch_asyncio.USM_AUTH_HMAC384_SHA512
        del v3arch_asyncio.USM_AUTH_HMAC384_SHA512
        try:
            with self.assertRaises(capabilities.CapabilityError) as ctx:
                capabilities.resolve_auth_protocol("SHA512")
            self.assertIn("SHA512", str(ctx.exception))
        finally:
            v3arch_asyncio.USM_AUTH_HMAC384_SHA512 = real_value

    def test_supported_auth_protocols_lists_the_switchs_ceiling(self):
        # decision 22: the switch offers only MD5 and SHA-1 for auth.
        # Whatever this client supports is a superset; MD5 and SHA must be
        # in it, or nothing in this repository's v3 examples could work.
        names = capabilities.supported_auth_protocols()
        self.assertIn("MD5", names)
        self.assertIn("SHA", names)

    def test_supported_priv_protocols_lists_the_switchs_ceiling(self):
        # decision 22: the switch offers DES, 3DES and AES for privacy.
        names = capabilities.supported_priv_protocols()
        self.assertIn("DES", names)
        self.assertIn("AES", names)


class ClientCapabilityDetectionTests(unittest.TestCase):
    """decision 20, decision 63: SubprocessBackend shells out to the local
    net-snmp binaries, so its capability check has to ask *them*, not
    pysnmp, what they support. lib.snmpaudit.cli_capabilities mirrors
    lib/snmp_common.sh's own `_snmp_client_protocols`/
    `snmp_require_protocol` (bash-toolkit worktree, read-only reference).

    MD5/DES are used as the "definitely supported" case and
    "NOT-A-REAL-ALGORITHM" as the "definitely unsupported" case, rather
    than hard-coding this machine's specific SHA-2/AES-256 gap, so these
    pass unchanged on a RHEL client that offers the full RFC 7860 set too
    (matching the bash suite's own tests/test_lib_bash.sh precedent).
    """

    def test_advertised_algorithms_include_the_universal_baseline(self):
        auth = cli_capabilities.client_auth_protocols()
        priv = cli_capabilities.client_priv_protocols()
        self.assertIsNotNone(auth)
        self.assertIsNotNone(priv)
        self.assertIn("MD5", auth)
        self.assertIn("DES", priv)

    def test_advertised_protocols_are_actually_in_the_live_help_text(self):
        # Independent oracle: re-parses the same live --help text with a
        # different extraction than cli_capabilities' own regex, so a
        # mutation that replaced the real parse with hard-coded constants
        # would disagree with this instead of trivially agreeing with it.
        raw_help = subprocess.run(
            ["snmpwalk", "--help"], capture_output=True, text=True, check=False
        )
        raw_text = raw_help.stdout + raw_help.stderr
        oracle_auth = re.findall(r"authentication protocol \(([^)]*)\)", raw_text)
        oracle_priv = re.findall(r"privacy protocol \(([^)]*)\)", raw_text)
        self.assertTrue(oracle_auth, "oracle found no auth protocol text to compare against")
        self.assertTrue(oracle_priv, "oracle found no priv protocol text to compare against")
        for name in cli_capabilities.client_auth_protocols():
            self.assertIn(name, oracle_auth[0].split("|"))
        for name in cli_capabilities.client_priv_protocols():
            self.assertIn(name, oracle_priv[0].split("|"))

    def test_a_supported_algorithm_is_accepted_without_raising(self):
        cli_capabilities.require_auth_protocol("MD5")
        cli_capabilities.require_priv_protocol("DES")

    def test_an_unsupported_auth_algorithm_is_refused_naming_the_client_not_a_credential(self):
        with self.assertRaises(cli_capabilities.ClientCapabilityError) as ctx:
            cli_capabilities.require_auth_protocol("NOT-A-REAL-ALGORITHM")
        message = str(ctx.exception)
        self.assertIn("does not support", message)
        self.assertIn("not a rejected credential", message)
        self.assertIn("NOT-A-REAL-ALGORITHM", message)
        self.assertNotIn("wrong password", message)
        self.assertNotIn("authentication failure", message)

    def test_an_unsupported_priv_algorithm_is_refused_the_same_way(self):
        with self.assertRaises(cli_capabilities.ClientCapabilityError) as ctx:
            cli_capabilities.require_priv_protocol("NOT-A-REAL-ALGORITHM")
        message = str(ctx.exception)
        self.assertIn("does not support", message)
        self.assertIn("not a rejected credential", message)

    def test_refusal_names_the_client_and_its_version(self):
        with self.assertRaises(cli_capabilities.ClientCapabilityError) as ctx:
            cli_capabilities.require_auth_protocol("NOT-A-REAL-ALGORITHM")
        self.assertIn(cli_capabilities._client_version(), str(ctx.exception))

    def test_sha256_is_refused_on_a_client_that_does_not_advertise_it(self):
        # Reproduces the exact defect measured against this repository's
        # own credentials format: SNMP_AUTH_PROTOCOL=SHA-256 against
        # net-snmp 5.6.2.1, which offers only MD5|SHA. Skips, rather than
        # false-failing, on a client new enough to actually support it.
        if "SHA-256" in (cli_capabilities.client_auth_protocols() or []):
            self.skipTest("this machine's net-snmp client already supports SHA-256")
        with self.assertRaises(cli_capabilities.ClientCapabilityError) as ctx:
            cli_capabilities.require_auth_protocol("SHA-256")
        self.assertIn("SHA-256", str(ctx.exception))

    def test_fails_closed_when_the_help_output_cannot_be_parsed(self):
        # An algorithm that would otherwise be accepted (MD5) must still be
        # refused when the client's own --help text does not match the
        # expected shape: guessing "probably fine" here is the unsafe
        # direction (decision 60 makes the same call for a credentials
        # file's permission bits).
        with (
            unittest.mock.patch(
                "lib.snmpaudit.cli_capabilities._help_text",
                return_value="this text mentions no protocols at all",
            ),
            self.assertRaises(cli_capabilities.ClientCapabilityError) as ctx,
        ):
            cli_capabilities.require_auth_protocol("MD5")
        self.assertIn("could not determine", str(ctx.exception))

    def test_fails_closed_when_the_client_binary_is_entirely_missing(self):
        with (
            unittest.mock.patch("lib.snmpaudit.cli_capabilities._help_text", return_value=""),
            self.assertRaises(cli_capabilities.ClientCapabilityError),
        ):
            cli_capabilities.require_priv_protocol("DES")


class SubprocessCliTokenTests(unittest.TestCase):
    """The net-snmp CLI token spelling SubprocessBackend and its
    snmp.conf directives both use (decision 51)."""

    def test_cli_auth_token_accepts_this_modules_own_spelling(self):
        self.assertEqual(_cli_auth_token("SHA"), "SHA")
        self.assertEqual(_cli_auth_token("SHA256"), "SHA-256")

    def test_cli_auth_token_accepts_net_snmps_hyphenated_spelling(self):
        self.assertEqual(_cli_auth_token("SHA-256"), "SHA-256")

    def test_cli_auth_token_rejects_an_unknown_name(self):
        from lib.snmpaudit.capabilities import CapabilityError

        with self.assertRaises(CapabilityError):
            _cli_auth_token("SHA3")

    def test_cli_priv_token_accepts_both_spellings(self):
        self.assertEqual(_cli_priv_token("AES192"), "AES-192")
        self.assertEqual(_cli_priv_token("AES-192"), "AES-192")

    def test_cli_priv_token_rejects_an_unknown_name(self):
        from lib.snmpaudit.capabilities import CapabilityError

        with self.assertRaises(CapabilityError):
            _cli_priv_token("BLOWFISH")


class SubprocessArgumentBuildingTests(unittest.TestCase):
    """decision 57: the community string and both SNMPv3 passphrases go
    into snmp.conf directives, never into argv. These are pure functions;
    no subprocess and no filesystem involved."""

    def test_conf_directive_lines_for_v2c_credentials(self):
        creds = Credentials(version="v2c", community="public")
        self.assertEqual(
            _conf_directive_lines(creds), ["defVersion 2c", "defCommunity public"]
        )

    def test_conf_directive_lines_for_v3_authpriv_credentials(self):
        creds = Credentials(
            version="v3",
            username="auditor",
            auth_protocol="SHA",
            auth_password="correcthorsebattery",
            priv_protocol="AES128",
            priv_password="staplecorrecthorse",
        )
        lines = _conf_directive_lines(creds)
        self.assertEqual(
            lines,
            [
                "defVersion 3",
                "defSecurityName auditor",
                "defSecurityLevel authPriv",
                "defAuthType SHA",
                "defAuthPassphrase correcthorsebattery",
                "defPrivType AES",
                "defPrivPassphrase staplecorrecthorse",
            ],
        )

    def test_non_secret_args_carries_the_snmp_context(self):
        creds = Credentials(version="v2c", community="public", context="vlan100")
        self.assertEqual(_non_secret_args(creds), ["-n", "vlan100"])

    def test_non_secret_args_is_empty_with_no_context(self):
        creds = Credentials(version="v2c", community="public")
        self.assertEqual(_non_secret_args(creds), [])

    def test_non_secret_args_never_contains_a_secret_or_a_secret_flag(self):
        creds = Credentials(
            version="v3",
            username="auditor",
            auth_protocol="SHA",
            auth_password="correcthorsebattery",
            priv_protocol="AES128",
            priv_password="staplecorrecthorse",
            context="vlan100",
        )
        args = _non_secret_args(creds)
        self.assertNotIn("-c", args)
        self.assertNotIn("-A", args)
        self.assertNotIn("-X", args)
        joined = " ".join(args)
        self.assertNotIn("correcthorsebattery", joined)
        self.assertNotIn("staplecorrecthorse", joined)

    def test_target_args_carry_the_timeout_and_retries(self):
        creds = Credentials(version="v2c", community="public")
        backend = SubprocessBackend("127.0.0.1", 11161, creds, timeout=3, retries=2)
        args = backend._target_args()
        self.assertIn("-t", args)
        self.assertEqual(args[args.index("-t") + 1], "3")
        self.assertIn("-r", args)
        self.assertEqual(args[args.index("-r") + 1], "2")

    def test_a_missing_client_binary_raises_walk_error_naming_path(self):
        creds = Credentials(version="v2c", community="public")
        backend = SubprocessBackend("127.0.0.1", 11161, creds)
        old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = ""
        try:
            with self.assertRaises(WalkError) as ctx:
                backend.get(OID_SYS_DESCR_0)
        finally:
            os.environ["PATH"] = old_path
        self.assertIn("PATH", str(ctx.exception))


class SubprocessBackendClientCapabilityTests(unittest.TestCase):
    """decision 20, decision 63: SubprocessBackend must refuse an
    auth/priv algorithm this machine's net-snmp client cannot perform,
    before ever invoking snmpget/snmpbulkwalk, naming the client and its
    version rather than surfacing net-snmp's own unclassified failure.
    Refusal happens before any network call, so none of this needs the
    lab running.
    """

    @staticmethod
    def _v3_creds(auth_protocol: str, priv_protocol: str) -> Credentials:
        return Credentials(
            version="v3",
            username="auditor",
            auth_protocol=auth_protocol,
            auth_password="correcthorsebattery",
            priv_protocol=priv_protocol,
            priv_password="staplecorrecthorse",
        )

    def _run_get_against_fake_tool(self, creds: Credentials, oid: str = OID_SYS_DESCR_0):
        """Point PATH at a fake snmpget/snmpbulkwalk (real system snmpwalk
        still reachable behind it, for a real capability check) and run
        ``backend.get(oid)``. Returns ``(row_or_None, exception_or_None,
        log_path)``; ``log_path`` exists, with the fake tool's logged argv
        inside it, only if the fake tool actually ran.
        """
        backend = SubprocessBackend("127.0.0.1", 11161, creds)
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp)
            log_path = bin_dir / "argv.log"
            install_fake_snmp_tool(bin_dir, "snmpget", log_path)
            install_fake_snmp_tool(bin_dir, "snmpbulkwalk", log_path)
            old_path = os.environ.get("PATH", "")
            os.environ["PATH"] = f"{bin_dir}{os.pathsep}{old_path}"
            try:
                row = backend.get(oid)
                return row, None, log_path.exists()
            except Exception as exc:  # noqa: BLE001 - re-raised to the caller as data
                return None, exc, log_path.exists()
            finally:
                os.environ["PATH"] = old_path

    def test_v2c_credentials_never_trigger_a_capability_check(self):
        creds = Credentials(version="v2c", community="public")
        row, exc, tool_ran = self._run_get_against_fake_tool(creds)
        self.assertIsNone(exc)
        self.assertEqual(row.value, "fake")
        self.assertTrue(tool_ran, "snmpget was never invoked")

    def test_a_supported_v3_algorithm_proceeds_to_invoke_the_client(self):
        creds = self._v3_creds(auth_protocol="MD5", priv_protocol="DES")
        row, exc, tool_ran = self._run_get_against_fake_tool(creds)
        self.assertIsNone(exc)
        self.assertEqual(row.value, "fake")
        self.assertTrue(tool_ran, "snmpget was never invoked")

    def test_an_unsupported_v3_auth_algorithm_is_refused_before_the_client_ever_runs(self):
        # Reproduces the measured defect directly: SNMP_AUTH_PROTOCOL=SHA-256
        # against this machine's net-snmp 5.6.2.1, which offers only
        # MD5|SHA. Skips, rather than false-failing, on a client new
        # enough to actually support SHA-256.
        if "SHA-256" in (cli_capabilities.client_auth_protocols() or []):
            self.skipTest("this machine's net-snmp client already supports SHA-256")
        creds = self._v3_creds(auth_protocol="SHA256", priv_protocol="AES")
        _row, exc, tool_ran = self._run_get_against_fake_tool(creds)
        self.assertFalse(tool_ran, "snmpget ran despite the unsupported algorithm")
        self.assertIsInstance(exc, cli_capabilities.ClientCapabilityError)
        message = str(exc)
        self.assertIn("SHA-256", message)
        self.assertIn("does not support", message)
        self.assertNotIn("Unclassified", message)

    def test_an_unsupported_v3_priv_algorithm_is_refused_before_the_client_ever_runs(self):
        if "AES-256" in (cli_capabilities.client_priv_protocols() or []):
            self.skipTest("this machine's net-snmp client already supports AES-256")
        creds = self._v3_creds(auth_protocol="SHA", priv_protocol="AES256")
        _row, exc, tool_ran = self._run_get_against_fake_tool(creds)
        self.assertFalse(tool_ran, "snmpget ran despite the unsupported algorithm")
        self.assertIsInstance(exc, cli_capabilities.ClientCapabilityError)
        self.assertIn("AES-256", str(exc))

    def test_fails_closed_when_the_clients_help_output_is_unparseable(self):
        creds = self._v3_creds(auth_protocol="MD5", priv_protocol="DES")
        with unittest.mock.patch(
            "lib.snmpaudit.cli_capabilities._help_text",
            return_value="garbage, no protocols mentioned here",
        ):
            _row, exc, tool_ran = self._run_get_against_fake_tool(creds)
        self.assertFalse(tool_ran, "snmpget ran despite unparseable --help output")
        self.assertIsInstance(exc, cli_capabilities.ClientCapabilityError)
        self.assertIn("could not determine", str(exc))


class SnmpConfEnvironmentTests(unittest.TestCase):
    """The temporary snmp.conf mechanism itself: created private, removed
    on exit, including on exception (decision 57)."""

    def test_creates_a_mode_700_directory_and_mode_600_file_carrying_the_secret(self):
        from lib.snmpaudit.backends.subprocess_backend import _snmp_conf_environment

        creds = Credentials(version="v2c", community="a-secret-community")
        with _snmp_conf_environment(creds) as env:
            conf_dir = Path(env["SNMPCONFPATH"])
            conf_file = conf_dir / "snmp.conf"
            self.assertEqual(conf_dir.stat().st_mode & 0o777, 0o700)
            self.assertEqual(conf_file.stat().st_mode & 0o777, 0o600)
            self.assertIn("a-secret-community", conf_file.read_text())
            self.assertNotIn(str(REPO_ROOT), str(conf_dir))
        self.assertFalse(conf_dir.exists())

    def test_removes_the_directory_even_when_the_caller_raises(self):
        from lib.snmpaudit.backends.subprocess_backend import _snmp_conf_environment

        creds = Credentials(version="v2c", community="public")
        captured_dir = None
        with self.assertRaises(RuntimeError), _snmp_conf_environment(creds) as env:
            captured_dir = Path(env["SNMPCONFPATH"])
            raise RuntimeError("boom")
        self.assertIsNotNone(captured_dir)
        self.assertFalse(captured_dir.exists())


class SecretsNeverReachArgvTests(unittest.TestCase):
    """decision 57's end-to-end proof: a fake ``snmpget``/``snmpbulkwalk``
    that logs its own argument list, driven through the real
    ``SubprocessBackend._run``, with actual net-snmp entirely out of the
    picture. If a secret ever reaches argv again, it shows up in this log.
    """

    @staticmethod
    def _install_fake_tool(bin_dir: Path, name: str, log_path: Path) -> None:
        script = bin_dir / name
        script.write_text(
            "#!/bin/sh\n"
            f'printf \'%s\\n\' "$*" >> "{log_path}"\n'
            'printf \'.1.3.6.1.2.1.1.1.0 fake\\n\'\n'
            "exit 0\n"
        )
        script.chmod(0o700)

    def test_v3_authpriv_walk_leaves_no_secret_in_the_logged_argv(self):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp)
            log_path = bin_dir / "argv.log"
            self._install_fake_tool(bin_dir, "snmpget", log_path)
            self._install_fake_tool(bin_dir, "snmpbulkwalk", log_path)

            creds = Credentials(
                version="v3",
                username="auditor",
                auth_protocol="SHA",
                auth_password="correcthorsebattery",
                priv_protocol="AES128",
                priv_password="staplecorrecthorse",
            )
            backend = SubprocessBackend("127.0.0.1", 11161, creds)

            old_path = os.environ.get("PATH", "")
            os.environ["PATH"] = f"{bin_dir}{os.pathsep}{old_path}"
            try:
                backend.get(OID_SYS_DESCR_0)
            finally:
                os.environ["PATH"] = old_path

            logged = log_path.read_text()
            self.assertNotIn("correcthorsebattery", logged)
            self.assertNotIn("staplecorrecthorse", logged)
            self.assertNotIn("-A", logged)
            self.assertNotIn("-X", logged)
            self.assertNotIn("-c", logged)


class RenderOctetsTests(unittest.TestCase):
    """decision 58: the one OctetString rendering both backends share."""

    def test_printable_bytes_decode_as_text(self):
        self.assertEqual(render_octets(b"GigabitEthernet1/0/1"), "GigabitEthernet1/0/1")

    def test_empty_bytes_render_as_the_empty_string(self):
        self.assertEqual(render_octets(b""), "")

    def test_nonprintable_bytes_render_as_colon_hex(self):
        self.assertEqual(
            render_octets(bytes.fromhex("001a6daabb01")), "00:1a:6d:aa:bb:01"
        )


class NormaliseCliValueHexHeuristicTests(unittest.TestCase):
    """decision 65: net-snmp's own signal for "this is a hex dump, not a
    printable string that happens to look like one" is trailing
    whitespace before the closing quote, not merely every token being two
    hex digits. "A0" satisfies the token pattern and is not a hex dump.
    """

    def test_a_printable_string_that_looks_like_hex_octets_is_left_alone(self):
        self.assertEqual(_normalise_cli_value('"A0"'), "A0")

    def test_a_genuine_hex_dump_carrying_net_snmps_trailing_space_decodes(self):
        self.assertEqual(
            _normalise_cli_value('"00 1A 6D AA BB 01 "'), "00:1a:6d:aa:bb:01"
        )


class IsStrictDescendantTests(unittest.TestCase):
    """decision 59: the rule that closes the walk-past-the-end class."""

    def test_a_child_oid_is_a_strict_descendant(self):
        self.assertTrue(is_strict_descendant("1.3.6.1.2.1.2.2.1.2", "1.3.6.1.2.1.2.2.1.2.1"))

    def test_the_prefix_itself_is_not_a_strict_descendant(self):
        self.assertFalse(is_strict_descendant("1.3.6.1.2.1.2.2.1.2", "1.3.6.1.2.1.2.2.1.2"))

    def test_a_numeric_sibling_is_not_a_strict_descendant(self):
        # 1.3.6.1.2.1.2.2.1.20 shares a digit string with .1.2, but is not
        # beneath it: the exact bug a naive startswith() check would miss.
        self.assertFalse(is_strict_descendant("1.3.6.1.2.1.2.2.1.2", "1.3.6.1.2.1.2.2.1.20"))

    def test_an_unrelated_oid_is_not_a_strict_descendant(self):
        self.assertFalse(is_strict_descendant("1.3.6.1.2.1.2.2.1.2", OID_SYS_DESCR_0))

    def test_leading_dots_are_ignored(self):
        self.assertTrue(is_strict_descendant(".1.3.6.1.2.1.2.2.1.2", "1.3.6.1.2.1.2.2.1.2.1"))


class WalkPastEndOfTreeFabricatesNothingTests(unittest.TestCase):
    """decision 59, without touching real net-snmp: a stubbed
    ``snmpbulkwalk`` reproducing the exact fabrication the review found
    (ten rows, each carrying the requested prefix itself and net-snmp's
    own end-of-view text) must not survive ``SubprocessBackend.walk``.
    """

    def test_the_fabricated_end_of_view_rows_are_filtered_out(self):
        prefix = OID_PAST_END_OF_TREE
        fabricated_line = (
            f'.{prefix} "No more variables left in this MIB View '
            '(It is past the end of the MIB tree)"\n'
        )
        fake_stdout = fabricated_line * 10

        with unittest.mock.patch(
            "lib.snmpaudit.backends.subprocess_backend.subprocess.run"
        ) as run:
            run.return_value = subprocess.CompletedProcess(
                args=["snmpbulkwalk"], returncode=0, stdout=fake_stdout, stderr=""
            )
            creds = Credentials(version="v2c", community="public")
            backend = SubprocessBackend("127.0.0.1", 11161, creds)
            rows = backend.walk(prefix)

        self.assertEqual(rows, [])

    def test_the_last_real_row_repeated_beside_end_of_view_is_filtered_out(self):
        # decision 64: the shape the earlier fix missed. Here the walk
        # runs off the end of the *whole* tree partway through a column
        # that does have data, so net-snmp's end-of-view message carries
        # the last real row's OID, not the requested prefix, and that OID
        # genuinely is a strict descendant of the column prefix. Only two
        # of these ten lines are real data.
        prefix = OID_CSW_SWITCH_MAC_ADDRESS
        end_of_view = "No more variables left in this MIB View (It is past the end of the MIB tree)"
        fake_stdout = (
            f'.{prefix}.1000 "00 1A 6D AA BB 00 "\n'
            f'.{prefix}.2000 "00 1A 6D AA CC 00 "\n'
            + (f".{prefix}.2000 {end_of_view}\n" * 8)
        )

        with unittest.mock.patch(
            "lib.snmpaudit.backends.subprocess_backend.subprocess.run"
        ) as run:
            run.return_value = subprocess.CompletedProcess(
                args=["snmpbulkwalk"], returncode=0, stdout=fake_stdout, stderr=""
            )
            creds = Credentials(version="v2c", community="public")
            backend = SubprocessBackend("127.0.0.1", 11161, creds)
            rows = backend.walk(prefix)

        self.assertEqual(
            rows,
            [
                Row(f"{prefix}.1000", "00:1a:6d:aa:bb:00"),
                Row(f"{prefix}.2000", "00:1a:6d:aa:cc:00"),
            ],
        )

    def test_a_no_such_instance_row_mid_walk_is_filtered_out(self):
        prefix = "1.3.6.1.2.1.2.2.1.2"
        fake_stdout = (
            f'.{prefix}.1 "GigabitEthernet1/0/1"\n'
            f'.{prefix}.2 No Such Instance currently exists at this OID\n'
            f'.{prefix}.3 "GigabitEthernet1/0/3"\n'
        )
        with unittest.mock.patch(
            "lib.snmpaudit.backends.subprocess_backend.subprocess.run"
        ) as run:
            run.return_value = subprocess.CompletedProcess(
                args=["snmpbulkwalk"], returncode=0, stdout=fake_stdout, stderr=""
            )
            creds = Credentials(version="v2c", community="public")
            backend = SubprocessBackend("127.0.0.1", 11161, creds)
            rows = backend.walk(prefix)

        self.assertEqual(
            rows,
            [
                Row(f"{prefix}.1", "GigabitEthernet1/0/1"),
                Row(f"{prefix}.3", "GigabitEthernet1/0/3"),
            ],
        )


class PysnmpTargetErrorTests(unittest.TestCase):
    """Item 6: a target this backend cannot even resolve must still raise
    WalkError, not pysnmp's own PySnmpError."""

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_an_unresolvable_host_raises_walk_error(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        # .invalid is reserved by RFC 2606 to never resolve.
        backend = PysnmpBackend(
            "this-host-does-not-resolve.invalid", 161, creds, timeout=1, retries=0
        )
        with self.assertRaises(WalkError):
            backend.get(OID_SYS_DESCR_0)


class ErrorTranslationTests(unittest.TestCase):
    """Capability 4: translate a failure into a diagnosis, from either
    backend's own error shape.

    Table-driven, but the expected substrings below are written out by
    hand rather than pulled from errors._CLI_TEXT_PATTERNS or
    errors._PYSNMP_INDICATION_MESSAGES: a test that reads its own
    expectations from the table under test cannot fail when an entry is
    deleted from that table, since the deleted entry disappears from both
    sides at once. Hand-written pairs, plus an explicit check that the
    result is not the generic "Unclassified" fallback, catch that.
    """

    # (raw net-snmp stderr text, a substring its diagnosis must contain)
    CLI_PATTERN_EXPECTATIONS: ClassVar[list[tuple[str, str]]] = [
        ("Timeout: No Response from 127.0.0.1:11161.", "credentials file"),
        ("snmpget: Unknown user name (noSuchName)", "SNMPv3 user"),
        ("Unknown Community (there is no community with this name)", "community string"),
        ("Authentication failure (incorrect password, community or key)", "digest did not match"),
        ("Decryption error", "privacy"),
        ("No response from 127.0.0.1:11161", "credentials file"),
    ]

    def test_every_cli_text_pattern_translates_to_a_specific_diagnosis(self):
        for raw, expected_substring in self.CLI_PATTERN_EXPECTATIONS:
            with self.subTest(raw=raw):
                message = errors.diagnose(raw)
                self.assertIn(expected_substring, message)
                self.assertNotIn("Unclassified", message)

    def test_translates_an_unclassified_cli_error_without_losing_it(self):
        message = errors.diagnose("some net-snmp error nobody mapped yet")
        self.assertIn("some net-snmp error nobody mapped yet", message)

    def test_none_indication_is_not_an_error(self):
        self.assertEqual(errors.diagnose(None), "No error.")

    # (pysnmp.proto.errind class name, a substring its diagnosis must contain)
    PYSNMP_INDICATION_EXPECTATIONS: ClassVar[list[tuple[str, str]]] = [
        ("RequestTimedOut", "credentials file"),
        ("UnknownCommunityName", "community string"),
        ("UnknownUserName", "SNMPv3 user"),
        ("WrongDigest", "digest did not match"),
        ("AuthenticationFailure", "digest did not match"),
        ("DecryptionError", "privacy"),
        ("EncryptionError", "privacy"),
        ("UnsupportedAuthProtocol", "authentication protocol"),
        ("UnsupportedPrivProtocol", "privacy protocol"),
        ("UnsupportedSecurityLevel", "security level"),
        ("NotInTimeWindow", "time window"),
        ("UnknownEngineID", "engine ID"),
        ("EngineIDMismatch", "engine ID"),
        ("NoSuchView", "view"),
        ("NotInView", "view"),
        ("NoAccessEntry", "authorised"),
        ("NoGroupName", "VACM group"),
    ]

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_every_pysnmp_indication_class_translates_to_a_specific_diagnosis(self):
        from pysnmp.proto import errind

        for class_name, expected_substring in self.PYSNMP_INDICATION_EXPECTATIONS:
            with self.subTest(class_name=class_name):
                indication_class = getattr(errind, class_name)
                indication = indication_class(f"synthetic {class_name} for this test")
                message = errors.diagnose(indication)
                self.assertIn(expected_substring, message)
                self.assertNotIn("Unclassified", message)

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_unrecognised_pysnmp_indication_keeps_its_own_message(self):
        from pysnmp.proto import errind

        message = errors.diagnose(errind.OidNotIncreasing("OID not increasing"))
        self.assertIn("OID not increasing", message)


@unittest.skipUnless(LAB_UP, "lab is not reachable; run lab/lab.sh up first")
class SubprocessBackendAgainstLabTests(unittest.TestCase):
    """The subprocess backend alone, which needs no Python packages at all
    (decision 6): it must work with pysnmp deliberately made unimportable."""

    def setUp(self):
        self.creds = Credentials(version="v2c", community="public")
        self.backend = SubprocessBackend(LAB_HOST, LAB_PORT, self.creds)

    def test_walks_ifDescr_and_returns_22_interfaces(self):
        rows = self.backend.walk(OID_IF_DESCR)
        self.assertEqual(len(rows), 22)
        self.assertEqual(rows[0], Row(f"{OID_IF_DESCR}.1", "GigabitEthernet1/0/1"))

    def test_gets_sysDescr(self):
        row = self.backend.get(OID_SYS_DESCR_0)
        self.assertIsNotNone(row)
        self.assertIn("Catalyst 9300", row.value)

    def test_probes_an_object_the_lab_does_not_implement_as_unsupported(self):
        self.assertEqual(
            probe(self.backend, OID_ENT_SENSOR_THRESHOLD_SEVERITY), Support.UNSUPPORTED
        )

    def test_probes_a_real_object_as_supported(self):
        self.assertEqual(probe(self.backend, f"{OID_IF_DESCR}.1"), Support.SUPPORTED)

    def test_wrong_community_raises_walk_error_from_probe_not_unsupported(self):
        # A credentials problem must never be reported as "MIB unsupported":
        # conflating the two is the exact bug this capability exists to
        # prevent (decision 16). Asserted through probe() itself, not
        # backend.get(): probe() catching WalkError and returning
        # UNSUPPORTED is the specific inversion that must fail this test.
        bad_creds = Credentials(version="v2c", community="wrong")
        backend = SubprocessBackend(LAB_HOST, LAB_PORT, bad_creds, timeout=1, retries=0)
        with self.assertRaises(WalkError):
            probe(backend, OID_SYS_DESCR_0)

    def test_walk_past_the_end_of_the_tree_fabricates_no_rows(self):
        # decision 59, reproduced against the real net-snmp binary and the
        # real lab, not a stub: confirms the fix holds end to end.
        rows = self.backend.walk(OID_PAST_END_OF_TREE)
        self.assertEqual(rows, [])

    def test_walking_the_last_populated_column_returns_only_its_real_rows(self):
        # decision 64, reproduced against the real net-snmp binary and the
        # real lab: walking the lexicographically last populated column
        # itself, not an empty instance past it, is where the fabrication
        # actually lived. Real net-snmp output, ten lines, two real rows.
        rows = self.backend.walk(OID_CSW_SWITCH_MAC_ADDRESS)
        self.assertEqual(
            rows,
            [
                Row(f"{OID_CSW_SWITCH_MAC_ADDRESS}.1000", "00:1a:6d:aa:bb:00"),
                Row(f"{OID_CSW_SWITCH_MAC_ADDRESS}.2000", "00:1a:6d:aa:cc:00"),
            ],
        )

    def test_gets_a_printable_string_that_looks_like_a_hex_dump(self):
        # decision 65, reproduced against the real net-snmp binary and the
        # real lab: "A0" must come back as "A0", not lower-cased as though
        # it were a genuine hex dump.
        row = self.backend.get(OID_ENT_PHYSICAL_HARDWARE_REV_1001)
        self.assertEqual(row, Row(OID_ENT_PHYSICAL_HARDWARE_REV_1001, "A0"))

    def test_runs_without_pysnmp_importable(self):
        # Proves the "no packages installed" path for real, rather than by
        # inspection: block pysnmp's import machinery and confirm the
        # subprocess backend still walks the lab successfully.
        blocked = {name: mod for name, mod in list(sys.modules.items()) if name == "pysnmp" or name.startswith("pysnmp.")}
        for name in blocked:
            del sys.modules[name]

        real_import = __builtins__["__import__"] if isinstance(__builtins__, dict) else __builtins__.__import__

        def guarded_import(name, *args, **kwargs):
            if name == "pysnmp" or name.startswith("pysnmp."):
                raise ImportError(f"blocked for this test: {name}")
            return real_import(name, *args, **kwargs)

        import builtins

        builtins.__import__ = guarded_import
        try:
            backend = SubprocessBackend(LAB_HOST, LAB_PORT, self.creds)
            rows = backend.walk(OID_IF_DESCR)
            self.assertEqual(len(rows), 22)
        finally:
            builtins.__import__ = real_import
            sys.modules.update(blocked)


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
@unittest.skipUnless(LAB_UP, "lab is not reachable; run lab/lab.sh up first")
class PysnmpBackendAgainstLabTests(unittest.TestCase):
    def setUp(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        self.creds = Credentials(version="v2c", community="public")
        self.backend = PysnmpBackend(LAB_HOST, LAB_PORT, self.creds)

    def test_walks_ifDescr_and_returns_22_interfaces(self):
        rows = self.backend.walk(OID_IF_DESCR)
        self.assertEqual(len(rows), 22)
        self.assertEqual(rows[0], Row(f"{OID_IF_DESCR}.1", "GigabitEthernet1/0/1"))

    def test_gets_sysDescr(self):
        row = self.backend.get(OID_SYS_DESCR_0)
        self.assertIsNotNone(row)
        self.assertIn("Catalyst 9300", row.value)

    def test_probes_an_object_the_lab_does_not_implement_as_unsupported(self):
        self.assertEqual(
            probe(self.backend, OID_ENT_SENSOR_THRESHOLD_SEVERITY), Support.UNSUPPORTED
        )

    def test_probes_a_real_object_as_supported(self):
        self.assertEqual(probe(self.backend, f"{OID_IF_DESCR}.1"), Support.SUPPORTED)

    def test_wrong_community_raises_walk_error_from_probe_not_unsupported(self):
        bad_creds = Credentials(version="v2c", community="wrong")
        backend = self.backend.__class__(LAB_HOST, LAB_PORT, bad_creds, timeout=1, retries=0)
        with self.assertRaises(WalkError):
            probe(backend, OID_SYS_DESCR_0)

    def test_walk_past_the_end_of_the_tree_fabricates_no_rows(self):
        rows = self.backend.walk(OID_PAST_END_OF_TREE)
        self.assertEqual(rows, [])

    def test_walking_the_last_populated_column_returns_only_its_real_rows(self):
        # decision 64: pysnmp's own lexicographicMode=False plus its
        # is_strict_descendant check already close this shape; this pins
        # that it stays closed rather than assuming it from the shared
        # helper alone.
        rows = self.backend.walk(OID_CSW_SWITCH_MAC_ADDRESS)
        self.assertEqual(
            rows,
            [
                Row(f"{OID_CSW_SWITCH_MAC_ADDRESS}.1000", "00:1a:6d:aa:bb:00"),
                Row(f"{OID_CSW_SWITCH_MAC_ADDRESS}.2000", "00:1a:6d:aa:cc:00"),
            ],
        )


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
@unittest.skipUnless(LAB_UP, "lab is not reachable; run lab/lab.sh up first")
class BothBackendsAgreeTests(unittest.TestCase):
    """Decision 6's acceptance test: both backends must return identical
    structures for the same walk against the lab."""

    def test_pysnmp_and_subprocess_backends_agree_on_a_walk(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_rows = PysnmpBackend(LAB_HOST, LAB_PORT, creds).walk(OID_IF_DESCR)
        subprocess_rows = SubprocessBackend(LAB_HOST, LAB_PORT, creds).walk(OID_IF_DESCR)
        self.assertEqual(pysnmp_rows, subprocess_rows)
        self.assertEqual(len(pysnmp_rows), 22)

    def test_pysnmp_and_subprocess_backends_agree_on_a_get(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_row = PysnmpBackend(LAB_HOST, LAB_PORT, creds).get(OID_SYS_DESCR_0)
        subprocess_row = SubprocessBackend(LAB_HOST, LAB_PORT, creds).get(OID_SYS_DESCR_0)
        self.assertEqual(pysnmp_row, subprocess_row)

    def test_pysnmp_and_subprocess_backends_agree_on_unsupported(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_backend = PysnmpBackend(LAB_HOST, LAB_PORT, creds)
        subprocess_backend = SubprocessBackend(LAB_HOST, LAB_PORT, creds)
        self.assertEqual(
            probe(pysnmp_backend, OID_ENT_SENSOR_THRESHOLD_SEVERITY),
            probe(subprocess_backend, OID_ENT_SENSOR_THRESHOLD_SEVERITY),
        )

    def test_pysnmp_and_subprocess_backends_agree_past_the_end_of_the_tree(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_rows = PysnmpBackend(LAB_HOST, LAB_PORT, creds).walk(OID_PAST_END_OF_TREE)
        subprocess_rows = SubprocessBackend(LAB_HOST, LAB_PORT, creds).walk(OID_PAST_END_OF_TREE)
        self.assertEqual(pysnmp_rows, subprocess_rows)
        self.assertEqual(pysnmp_rows, [])

    def test_pysnmp_and_subprocess_backends_agree_on_the_last_populated_column(self):
        # decision 64: the shape an empty-subtree walk cannot exercise.
        # Both backends must return the same two real rows, not the ten
        # the subprocess side fabricated before the fix.
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_rows = PysnmpBackend(LAB_HOST, LAB_PORT, creds).walk(OID_CSW_SWITCH_MAC_ADDRESS)
        subprocess_rows = SubprocessBackend(LAB_HOST, LAB_PORT, creds).walk(
            OID_CSW_SWITCH_MAC_ADDRESS
        )
        self.assertEqual(pysnmp_rows, subprocess_rows)
        self.assertEqual(len(pysnmp_rows), 2)


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
@unittest.skipUnless(LAB_UP, "lab is not reachable; run lab/lab.sh up first")
class BothBackendsAgreeAcrossSmiTypesTests(unittest.TestCase):
    """decision 58: the two backends must agree across every SMI type this
    repository walks, not merely the printable-string case the previous
    round's agreement test happened to cover. Each OID below is a cited
    row (reference/oids.csv) and its expected value is pinned explicitly,
    so a coincidental agreement on the wrong value cannot pass silently.
    """

    # label -> (oid, expected pinned value)
    CASES: ClassVar[dict[str, tuple[str, str]]] = {
        "OctetString-with-nonprintables (ifPhysAddress.1)": (
            OID_IF_PHYS_ADDRESS_1, "00:1a:6d:aa:bb:01",
        ),
        "enumerated INTEGER (ifAdminStatus.1)": (OID_IF_ADMIN_STATUS_1, "1"),
        "TimeTicks (sysUpTime.0)": (OID_SYS_UPTIME_0, "123456789"),
        "OID-valued (sysObjectID.0)": (OID_SYS_OBJECT_ID_0, "1.3.6.1.4.1.9.1.2494"),
        "empty (entPhysicalSerialNum.1)": (OID_ENT_PHYSICAL_SERIAL_NUM_EMPTY, ""),
        "printable string that looks like hex (entPhysicalHardwareRev.1001)": (
            OID_ENT_PHYSICAL_HARDWARE_REV_1001, "A0",
        ),
    }

    def test_backends_agree_on_the_pinned_value_for_each_smi_type(self):
        from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

        creds = Credentials(version="v2c", community="public")
        pysnmp_backend = PysnmpBackend(LAB_HOST, LAB_PORT, creds)
        subprocess_backend = SubprocessBackend(LAB_HOST, LAB_PORT, creds)
        for label, (oid, expected_value) in self.CASES.items():
            with self.subTest(label):
                pysnmp_row = pysnmp_backend.get(oid)
                subprocess_row = subprocess_backend.get(oid)
                self.assertEqual(pysnmp_row, subprocess_row)
                self.assertEqual(pysnmp_row.value, expected_value)


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
class DeadApiReproductionTests(unittest.TestCase):
    """The executable reproduction the lesson cites (decision 21): the
    pre-2024 synchronous camelCase entry point is gone in pysnmp 7.x."""

    def test_old_synchronous_camelcase_hlapi_import_is_gone(self):
        with self.assertRaises(ImportError):
            from pysnmp.hlapi import nextCmd  # noqa: F401


if __name__ == "__main__":
    unittest.main()
