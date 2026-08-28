#!/usr/bin/env python3
"""Exercises lib/snmpaudit against the offline lab, plus pure-logic unit tests
that need no network at all.

Four capabilities, mirroring the bash toolkit (docs/06, decisions 6, 16, 20):

1. Credentials loaded from a file, never a literal or the command line, and
   never echoed back by ``repr()``.
2. Capability detection: an auth/priv algorithm name this client cannot
   provide raises a clear error rather than an opaque one.
3. MIB support probing: an object the agent does not implement is reported
   unsupported, never silently empty (decision 16).
4. Error translation: a failure from either backend maps to a diagnosis a
   reader can act on.

Plus the thing that makes the package usable on a locked-down host: a
subprocess backend that shells out to net-snmp, agreeing byte-for-byte with
the pysnmp backend on the same walk against the lab (decision 6).

Requires ``lab/lab.sh up`` to already be running against 127.0.0.1:11161
before the network-touching tests run (mirrors tests/test_lab.sh; this file
does not start or stop the lab itself, since several later slices will need
it running concurrently). pysnmp-dependent tests skip with a clear reason
when pysnmp is not importable, so this file still runs, in reduced form, on
a host with no packages installed (decision 50).

Uses unittest, not pytest (decision 26), so it runs on a stock host.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

from lib.snmpaudit import errors
from lib.snmpaudit.backends import Row, WalkError
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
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

LAB_HOST = "127.0.0.1"
LAB_PORT = 11161

# Numeric OIDs this test walks or probes. Every one is a cited row in
# reference/oids.csv; this file introduces none of its own.
OID_IF_DESCR = "1.3.6.1.2.1.2.2.1.2"
OID_SYS_DESCR_0 = "1.3.6.1.2.1.1.1.0"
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


def write_credentials_file(text: str) -> Path:
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".env", delete=False, prefix="snmpaudit-creds-"
    ) as handle:
        handle.write(text)
    return Path(handle.name)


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

    def test_loads_v3_authpriv_credentials_from_a_file(self):
        path = write_credentials_file(
            "# comment lines and blank lines are ignored\n"
            "SNMP_VERSION=v3\n"
            "SNMP_USERNAME=auditor\n"
            "SNMP_AUTH_PROTOCOL=SHA\n"
            "SNMP_AUTH_PASSWORD=correcthorsebattery\n"
            "SNMP_PRIV_PROTOCOL=AES128\n"
            "SNMP_PRIV_PASSWORD=staplecorrecthorse\n"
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
            "SNMP_USERNAME=auditor\n"
            "SNMP_PRIV_PROTOCOL=AES128\n"
            "SNMP_PRIV_PASSWORD=staplecorrecthorse\n"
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


class ErrorTranslationTests(unittest.TestCase):
    """Capability 4: translate a failure into a diagnosis, from either
    backend's own error shape."""

    def test_translates_a_cli_timeout(self):
        message = errors.diagnose("Timeout: No Response from 127.0.0.1:11161.")
        self.assertIn("credentials file", message)

    def test_translates_an_unclassified_cli_error_without_losing_it(self):
        message = errors.diagnose("some net-snmp error nobody mapped yet")
        self.assertIn("some net-snmp error nobody mapped yet", message)

    def test_none_indication_is_not_an_error(self):
        self.assertEqual(errors.diagnose(None), "No error.")

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_translates_a_pysnmp_request_timed_out(self):
        from pysnmp.proto import errind

        message = errors.diagnose(errind.RequestTimedOut("No SNMP response received before timeout"))
        self.assertIn("credentials file", message)

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_translates_a_pysnmp_wrong_digest_as_an_auth_failure(self):
        from pysnmp.proto import errind

        message = errors.diagnose(errind.WrongDigest("Wrong SNMP PDU digest"))
        self.assertIn("auth", message.lower())

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_translates_a_pysnmp_decryption_error_as_a_privacy_failure(self):
        from pysnmp.proto import errind

        message = errors.diagnose(
            errind.DecryptionError("Ciphering services not available or ciphertext is broken")
        )
        self.assertIn("privacy", message.lower())

    @unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
    def test_unrecognised_pysnmp_indication_keeps_its_own_message(self):
        from pysnmp.proto import errind

        message = errors.diagnose(errind.OidNotIncreasing("OID not increasing"))
        self.assertIn("OID not increasing", message)


@unittest.skipUnless(LAB_UP, "lab is not reachable on 127.0.0.1:11161; run lab/lab.sh up first")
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

    def test_wrong_community_raises_walk_error_not_unsupported(self):
        # A credentials problem must never be reported as "MIB unsupported":
        # conflating the two is the exact bug this capability exists to
        # prevent (decision 16).
        bad_creds = Credentials(version="v2c", community="wrong")
        backend = SubprocessBackend(LAB_HOST, LAB_PORT, bad_creds, timeout=1, retries=0)
        with self.assertRaises(WalkError):
            backend.get(OID_SYS_DESCR_0)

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
@unittest.skipUnless(LAB_UP, "lab is not reachable on 127.0.0.1:11161; run lab/lab.sh up first")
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

    def test_wrong_community_raises_walk_error_not_unsupported(self):
        bad_creds = Credentials(version="v2c", community="wrong")
        backend = self.backend.__class__(LAB_HOST, LAB_PORT, bad_creds, timeout=1, retries=0)
        with self.assertRaises(WalkError):
            backend.get(OID_SYS_DESCR_0)


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
@unittest.skipUnless(LAB_UP, "lab is not reachable on 127.0.0.1:11161; run lab/lab.sh up first")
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


@unittest.skipUnless(PYSNMP_AVAILABLE, "pysnmp is not installed; pip install -r requirements.txt")
class DeadApiReproductionTests(unittest.TestCase):
    """The executable reproduction the lesson cites (decision 21): the
    pre-2024 synchronous camelCase entry point is gone in pysnmp 7.x."""

    def test_old_synchronous_camelcase_hlapi_import_is_gone(self):
        with self.assertRaises(ImportError):
            from pysnmp.hlapi import nextCmd  # noqa: F401


if __name__ == "__main__":
    unittest.main()
