# Walking with Python

This lesson covers `lib/snmpaudit`, the Python counterpart to the bash toolkit
in `lib/snmp_common.sh`: the same four capabilities (credentials from a
file, capability detection, MIB support probing, and error translation),
plus a choice of two backends, one over the `pysnmp` library and one that
shells out to net-snmp's own command-line tools. It assumes `docs/01`
through `docs/03` for the protocol and MIB material; nothing here restates
GETBULK's `N + (M × R)` formula or how an index OID decodes, only how to
reach those operations from Python.

Every example below ran against `lab/lab.sh up` (`docs/08`) and is labelled
simulated. Every OID it prints is a cited row in `reference/oids.csv`.

## The dead API, reproduced

If you have read a pysnmp tutorial from before 2024, it opens like this:

```python
from pysnmp.hlapi import nextCmd
```

Run it against the version this repository pins, and you get an
`ImportError`, not a walk:

```
$ python3 -c "from pysnmp.hlapi import nextCmd"
Traceback (most recent call last):
  File "<string>", line 1, in <module>
    from pysnmp.hlapi import nextCmd
ImportError: cannot import name 'nextCmd' from 'pysnmp.hlapi' (unknown location)
```

That is not a broken install. `pysnmp` 7.x removed the synchronous,
camelCase `hlapi` entirely. There is no version compatibility shim, and
there will not be one: the maintainers moved to an asyncio-only
implementation on purpose (decision 11, decision 21). Every call is now
snake_case, and it lives under a different import path:

```python
from pysnmp.hlapi.v3arch.asyncio import (
    get_cmd, walk_cmd, bulk_cmd, is_end_of_mib,
    SnmpEngine, CommunityData, UsmUserData, UdpTransportTarget, ContextData,
    USM_AUTH_HMAC96_SHA, USM_PRIV_CFB128_AES,
)
from pysnmp.smi.rfc1902 import ObjectIdentity, ObjectType
```

`nextCmd` is now `walk_cmd`; `getCmd` is `get_cmd`; `bulkCmd` is
`bulk_cmd`. Every one of them is now `async def`, so it needs `await` and
an event loop, not a bare function call.

`tests/test_lib_python.py`'s `DeadApiReproductionTests` runs the import
above and asserts it raises `ImportError`, so this claim stays true as
pysnmp releases change.

## Getting one object

```python
import asyncio
from pysnmp.hlapi.v3arch.asyncio import (
    SnmpEngine, CommunityData, UdpTransportTarget, ContextData, get_cmd,
)
from pysnmp.smi.rfc1902 import ObjectIdentity, ObjectType

async def main():
    engine = SnmpEngine()
    target = await UdpTransportTarget.create(("127.0.0.1", 11161))
    error_indication, error_status, error_index, var_binds = await get_cmd(
        engine, CommunityData("public", mpModel=1), target, ContextData(),
        ObjectType(ObjectIdentity("1.3.6.1.2.1.1.1.0")),
    )
    print(var_binds[0])

asyncio.run(main())
```

`lib/snmpaudit` wraps exactly this shape so a script never repeats it.
`PysnmpBackend.get()` runs the coroutine and hands back a plain
`Row(oid, value)`:

```python
from lib.snmpaudit.credentials import Credentials
from lib.snmpaudit.backends.pysnmp_backend import PysnmpBackend

creds = Credentials(version="v2c", community="public")
backend = PysnmpBackend("127.0.0.1", 11161, creds)
row = backend.get("1.3.6.1.2.1.1.1.0")
```

```
>>> row
Row(oid='1.3.6.1.2.1.1.1.0', value='Cisco IOS-XE Software, Catalyst 9300 Stack (2 members), Catalyst L3 Switch Software (CAT9K_IOSXE), Version 17.12.4, RELEASE SOFTWARE (fc3), Copyright (c) 1986-2025 by Cisco Systems, Inc. [SIMULATED - snmpsim fixture, not a hardware capture]')
```

A target this backend cannot even resolve, such as a typo'd hostname,
does not leak `pysnmp.error.PySnmpError` past this interface: `get()` and
`walk()` raise `WalkError` for that too, the same as a wrong credential or
a timeout.

## Walking: a gotcha `walk_cmd` will not warn you about

`walk_cmd` takes one `ObjectType` and yields `varBinds` until it decides to
stop. The natural assumption is that it stops once the results leave the
OID you asked for, the way `snmpbulkwalk` does by default. That assumption
is wrong. Left at its own default, `walk_cmd` keeps going until it hits
`endOfMibView`, which means the end of everything the agent has, not the
end of the table you asked about:

```python
rows = []
async for error_indication, error_status, error_index, var_binds in walk_cmd(
    engine, CommunityData("public", mpModel=1), target, ContextData(),
    ObjectType(ObjectIdentity("1.3.6.1.2.1.2.2.1.2")),  # IF-MIB::ifDescr
):
    rows.extend(var_binds)
```

Against the lab, `IF-MIB::ifDescr` has 22 rows, one per interface. This
loop returns 1,638: every remaining object in the fixture, because
nothing told `walk_cmd` to stop at the `ifDescr` boundary. The option that
does is `lexicographicMode=False`, documented in pysnmp's own signature as
stopping "when all response MIB variables leave the scope of initial MIB
variables in `varBinds`", the walk you actually wanted:

```python
async for error_indication, error_status, error_index, var_binds in walk_cmd(
    engine, CommunityData("public", mpModel=1), target, ContextData(),
    ObjectType(ObjectIdentity("1.3.6.1.2.1.2.2.1.2")),
    lexicographicMode=False,
):
    ...
```

`lib.snmpaudit.backends.pysnmp_backend.PysnmpBackend.walk()` always passes
`lexicographicMode=False`. It also rejects, defensively, any row pysnmp
still hands back that is not a strict descendant of the requested prefix
(decision 59): `lexicographicMode=False` should already stop at the
boundary, but the guard is unconditional so both backends enforce the same
rule rather than one leaning on a library default. `SubprocessBackend`
carries the identical check for its own reason, described below.

```python
rows = backend.walk("1.3.6.1.2.1.2.2.1.2")
```

```
>>> len(rows), rows[0]
(22, Row(oid='1.3.6.1.2.1.2.2.1.2.1', value='GigabitEthernet1/0/1'))
```

## Credentials from a file, never a literal or the command line

`lib.snmpaudit.credentials` reads a flat `KEY=VALUE` file: the `.env`
shape this repository's own `.gitignore` already assumes (`.env` and
`*.env` are ignored; `*.env.example` is kept). `#` starts a comment only in
column one; a `#` inside a value is kept literally, so a secret containing
one is never silently truncated. The file must not be world-readable
(decision 60): `load_credentials` refuses to read one that is, and refuses
just as hard when it cannot determine the file's permissions at all,
because loading a file this process cannot prove is protected is the
unsafe direction to guess in.

One credentials file, one format, shared by both language toolkits
(decision 51). The key names follow net-snmp's own vocabulary, the same
ones `lib/snmp_common.sh` (the bash toolkit) reads and writes, since that
is what a network engineer already reads in `snmpget --help`:

SNMPv2c:

```
SNMP_VERSION=2c
SNMP_COMMUNITY=public
```

SNMPv3 `authPriv`:

```
SNMP_VERSION=3
SNMP_SECURITY_LEVEL=authPriv
SNMP_USER=auditor
SNMP_AUTH_PROTOCOL=SHA
SNMP_AUTH_PASSPHRASE=<passphrase>
SNMP_PRIV_PROTOCOL=AES
SNMP_PRIV_PASSPHRASE=<passphrase>
```

`load_credentials` also accepts `SNMP_VERSION=v2c`/`v3` and algorithm
names without net-snmp's hyphen, such as `SHA256` for `SHA-256`: those
spellings were already shared between the two toolkits before this round.
`SNMP_VERSION=1` is refused outright: this repository never speaks
SNMPv1 (decision 5), and accepting it here would let a v1 file slip past
`probe()`'s guarantee below, since `CommunityData` would build a v1
request while nothing else in this module expects one.

This module's own former key names for a v3 file — `SNMP_USERNAME`,
`SNMP_AUTH_PASSWORD`, `SNMP_PRIV_PASSWORD` — are refused, not accepted as
aliases (decision 62): nothing has shipped against them, and a silent
alias would let a typo of some other key pass unnoticed just as easily. A
file using one of them, or any other key this format doesn't recognise,
is refused with the canonical name in the error.

`SNMP_CONTEXT` is optional and blank by default. `SNMP_SECURITY_LEVEL` is
one of `noAuthNoPriv`, `authNoPriv` or `authPriv`; if the key is left out
of a v3 file, it defaults to `authPriv`, matching `lib/snmp_common.sh`'s
own default. Either way, whatever level is in force — stated or defaulted
— is validated against which secrets the file actually sets, so a file can
never claim `authPriv` while leaving a passphrase out:

```python
from lib.snmpaudit.credentials import load_credentials

creds = load_credentials("/path/to/credentials.env")
```

And a `Credentials` object never prints its own secrets back, including
by accident in a log line or a debugger:

```
>>> repr(creds)
Credentials(version='v2c', community=<redacted>)
```

An SNMPv3 file's `repr()` shows the username (not a secret, and useful in
a log line) and redacts both passphrases the same way.

**How the secret actually stays out of the command line.** `PysnmpBackend`
never has this problem: `CommunityData` and `UsmUserData` are Python
objects, not command-line arguments. `SubprocessBackend` does, since it
drives `snmpget`/`snmpbulkwalk` as external processes, and an earlier
version of this module put the community string and both SNMPv3
passphrases on that process's argument list with `-c`/`-A`/`-X`. That
looked safe under the one check that is easy to reach for: `ps` never
showed them, because net-snmp overwrites its own `argv` during option
parsing. It was not safe at the moment the process was created. Execution
auditing on the primary target (RHEL's `auditd`, watching `execve`)
records the argument list *before* that overwrite happens, and a caller
running under `set -x` prints it too (decision 57).

The fix moves every secret out of the argument list entirely.
`SubprocessBackend` writes a `snmp.conf` to a directory it creates with
`tempfile.mkdtemp()`, outside this repository, chmods the directory `700`
and the file `600`, and points `SNMPCONFPATH` at it for that one
subprocess call. The file carries `defVersion`, `defCommunity` (v2c) or
`defSecurityName`/`defSecurityLevel`/`defAuthType`/`defAuthPassphrase`/
`defPrivType`/`defPrivPassphrase` (v3): net-snmp's own default-value
directives, each documented in `man snmp.conf` as exactly what the
matching command-line flag would have set. The directory is removed on
exit, including when the caller raises. What is left in `argv` is only
what was never a secret: the target, the OID, the timeout and retry
counts, and the SNMPv3 context if one is set. Verified directly against
the lab, with no `-c` anywhere on the command line:

```
$ SNMPCONFPATH=/tmp/snmpaudit-conf-xyz snmpget -Oqn 127.0.0.1:11161 1.3.6.1.2.1.1.5.0
.1.3.6.1.2.1.1.5.0 lab-c9300-stack01
```

(`/tmp/snmpaudit-conf-xyz` stands in for the actual, randomly-named
directory `tempfile.mkdtemp()` creates; the point being verified is that no
`-c` flag appears anywhere on this command line at all.)

This closes the gap for the two channels above (`execve` auditing,
`set -x`), because the argument list itself no longer carries the secret.
It does not, and cannot, close every channel a determined process on the
same machine has: a `snmp.conf` readable only by its owner is still
readable by that owner's other processes, and by root. That is the same
limit any file-based secret has. `tests/test_lib_python.py`'s
`SecretsNeverReachArgvTests` proves the argument-list half directly: a
fake `snmpget` logs its own `$*`, and a v3 `authPriv` walk through
`SubprocessBackend` leaves no passphrase in that log.

## Capability detection: refuse an unsupported algorithm cleanly

Decision 22 settled what this repository's own target switch offers:
`MD5` or `SHA` for authentication, `DES`, `3DES`, or `AES` at 128, 192 or
256 bits for privacy, nothing newer. But the reader's own `pysnmp` install
might be pinned to an older release that predates a given algorithm
constant entirely, and importing a missing one directly raises an
`ImportError` at module load, naming a symbol instead of an algorithm.
`lib.snmpaudit.capabilities` looks the algorithm up by name against
whatever `pysnmp.hlapi.v3arch.asyncio` this host actually has installed,
and raises a message that says which algorithm and why:

```python
from lib.snmpaudit import capabilities

capabilities.resolve_auth_protocol("SHA")      # fine
capabilities.resolve_auth_protocol("SHA3")      # CapabilityError: unknown name
capabilities.resolve_auth_protocol("SHA512")    # CapabilityError if this pysnmp lacks it
```

`resolve_auth_protocol` and `resolve_priv_protocol` are what
`PysnmpBackend` calls internally when a `Credentials` object carries v3
algorithm names, so a script never has to call them directly unless it
wants to validate a credentials file up front. Both accept either
spelling a credentials file may carry (`SHA256` or `SHA-256`; decision
51). `SubprocessBackend` translates the same two spellings through its
own `_cli_auth_token`/`_cli_priv_token`, into net-snmp's `-a`/`-x` token
spelling; `tests/test_lib_python.py` unit-tests both directly, along
with the `snmp.conf` lines and the non-secret argument list described
above, with no network involved.

That translation alone answers "is this a name net-snmp accepts?", not
"does *this machine's* net-snmp accept it": `capabilities` checks the
installed `pysnmp`, which is a Python package a reader controls with
`pip`, but `SubprocessBackend` shells out to whatever `snmpget` and
`snmpbulkwalk` binaries happen to already be on `PATH`, and their age is
entirely outside this repository's control. Without a check against the
actual local binary, a credentials file asking for an algorithm this
machine's net-snmp is too old to offer reached net-snmp itself, which
failed with its own flag or crypto error, three frames down and
indistinguishable from a rejected credential:

```
$ python3 -c "..."
WalkError: Unclassified SNMP client error: No log handling enabled - using stderr logging ...
```

`lib.snmpaudit.cli_capabilities` closes that gap the same way
`lib/snmp_common.sh`'s own `_snmp_client_protocols`/
`snmp_require_protocol` do (bash and Python toolkits read the same
`snmpwalk --help` text, since every net-snmp client tool documents the
same v3 auth/priv option set and `--help` needs no network access):
`SubprocessBackend.get()`/`walk()` call it before running `snmpget` or
`snmpbulkwalk` at all, and it refuses with a message naming the client
and its version rather than a bare algorithm name:

```
$ python3 -c "
from lib.snmpaudit.credentials import Credentials
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit import cli_capabilities

creds = Credentials(
    version='v3', username='auditor',
    auth_protocol='SHA-256', auth_password='correcthorsebattery',
    priv_protocol='AES', priv_password='staplecorrecthorse',
)
try:
    SubprocessBackend('127.0.0.1', 11161, creds).get('1.3.6.1.2.1.1.1.0')
except cli_capabilities.ClientCapabilityError as exc:
    print(f'{type(exc).__name__}: {exc}')
"
ClientCapabilityError: this machine's SNMP client (NET-SNMP version: 5.6.2.1) does not support authentication protocol 'SHA-256'. It offers: MD5, SHA. This is a limitation of the client on THIS machine, not a rejected credential: no request was sent. Pick one of the algorithms above, or run this against a newer net-snmp build.
```

The bash toolkit refuses the same credentials file the same way, on the
same machine:

```
$ bash -c '. lib/snmp_common.sh; snmp_require_protocol auth SHA-256'
snmp_require_protocol: this machine's SNMP client (NET-SNMP version: 5.6.2.1) does not support authentication protocol 'SHA-256'.
  It offers: MD5 SHA.
  This is a limitation of the client on THIS machine, not a rejected credential:
  no request was sent. Pick one of the algorithms above, or run this against a
  newer net-snmp build.
```

`ClientCapabilityError` is its own type, not a `WalkError`, for the same
reason `CapabilityError` above is not one: a caller that only catches
`WalkError` (`mib_support.probe()`, covered further down this lesson)
must not silently mistake a client limitation for a failed request. If
`snmpwalk --help`'s output does not contain the `"... protocol
(A|B|...)"` text this parse expects at all, whether from a net-snmp
release that changed its wording or a missing binary, `cli_capabilities`
fails closed and refuses, rather than guessing "probably fine". Decision
60 already chose that same direction for a credentials file whose
permission bits cannot be read.
`tests/test_lib_python.py`'s `ClientCapabilityDetectionTests` and
`SubprocessBackendClientCapabilityTests` cover both the refusal and this
fail-closed path, using `MD5`/`DES` (supported by every net-snmp release)
and a made-up algorithm name, rather than hard-coding this machine's
particular SHA-2/AES-256 gap, so they pass unchanged against a RHEL
client that offers the full RFC 7860 set. A v2c credentials file, or a
v3 `noAuthNoPriv` one, never reaches this check at all: there is no
client-side algorithm choice to have an opinion about.

## MIB support probing: unsupported, never empty

No published support list is authoritative for what a given switch
answers (`reference/mib-support-notes.md`, decision 16). The only
reliable check is asking the agent directly, and asking correctly matters:
a `walk()` of a table the agent does not implement at all returns an empty
list, and so does a `walk()` of a table the agent does implement that
simply has no rows populated yet. Those are different facts, and a script
that cannot tell them apart will report a real gap in configuration as if
the whole feature were unsupported by the platform.

`lib.snmpaudit.mib_support.probe()` asks about one instance with a
targeted `get()`, and reports `Support.SUPPORTED` or
`Support.UNSUPPORTED` rather than an empty structure either way. Against
the lab, `CISCO-ENTITY-SENSOR-MIB::entSensorThresholdSeverity` is a real
example: it is a cited object (`reference/oids.csv`), but the fixture
generator never emits it, so the lab genuinely does not answer it, the
same shape a real switch that has no configured sensor thresholds would
produce:

```python
from lib.snmpaudit.mib_support import probe, Support

probe(backend, "1.3.6.1.4.1.9.9.91.1.2.1.1.2.1.1")
```

```
>>> probe(backend, "1.3.6.1.4.1.9.9.91.1.2.1.1.2.1.1")
<Support.UNSUPPORTED: 'unsupported'>
```

`probe()` does not swallow a real request failure into the same result.
Wrong credentials or an unreachable agent raise `WalkError`, not
`Support.UNSUPPORTED`: conflating the two is exactly the failure decision
16 exists to prevent. `tests/test_lib_python.py` asserts this by calling
`probe()` itself with a wrong community string and checking it raises
`WalkError`, for both backends, not by checking the lower-level `get()`
call `probe()` happens to make internally; a version of `probe()` that
caught `WalkError` and returned `UNSUPPORTED` would fail that assertion.

## Error translation

`lib.snmpaudit.errors.diagnose()` takes whatever either backend hands it,
a `pysnmp.proto.errind.ErrorIndication` instance, or the stderr text one
of net-snmp's own tools printed, and returns a diagnosis instead of a bare
exception:

```
>>> errors.diagnose("Timeout: No Response from 127.0.0.1:11161.")
'No response before the timeout. This usually means the agent never saw a request it accepted: check that the agent is reachable, that the community string or SNMPv3 credentials in the credentials file are correct, and that no ACL or firewall between here and the agent is blocking the request.'
```

pysnmp's own indications are matched by class name (`WrongDigest`,
`DecryptionError`, `UnknownUserName`, and so on), not by their default
message text, since that text is a constructor default individual raises
can and do override. Anything not recognised keeps its own message
instead of being swallowed silently: an unmapped failure that still says
what happened beats a generic one that hides it.
`tests/test_lib_python.py`'s `ErrorTranslationTests` is table-driven over
every pattern `diagnose()` matches and every pysnmp indication class it
maps, so a deleted or reworded entry shows up as a specific failing case
rather than a coincidentally-passing suite.

## The subprocess backend: when `pip install` is not an option

`lib.snmpaudit.backends.subprocess_backend.SubprocessBackend` implements
the same `get()` / `walk()` shape as `PysnmpBackend`, over `snmpget` and
`snmpbulkwalk` instead of `pysnmp` (decision 6). Use it on a jump box
where installing Python packages is not permitted, or is simply not worth
the argument: it needs only net-snmp's command-line tools, already on
most enterprise hosts or a single `dnf install net-snmp-utils` away.

```python
from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend

backend = SubprocessBackend("127.0.0.1", 11161, creds)
rows = backend.walk("1.3.6.1.2.1.2.2.1.2")
```

**Both backends return the same `Row` for the same request, across every
SMI type this repository walks, not merely the printable-string case that
happens to need no extra care.** That took pinning the rendering
explicitly (decision 58), because neither underlying tool's default agrees
with the other, or even with itself:

- `SubprocessBackend` pins `MIBS=""` and the `-Oe`/`-Ot` output flags on
  every call. Without them, `ifAdminStatus` prints `up` once this
  repository's own MIB-fetch script (a later slice) has installed IF-MIB,
  and `1` before that, which would have silently changed this lesson's
  output the moment that other slice landed. Pinned, an enumerated
  `INTEGER` always renders as its raw number and a `TimeTicks` always
  renders as its raw hundredths-of-a-second count.
- `PysnmpBackend`, with no MIB compiled in, already renders those two the
  same raw way by default; nothing needed pinning there.
- An `OctetString` is where the two tools disagree most: net-snmp quotes
  every one and falls back to a space-separated hex dump for a binary
  value like a MAC address, while pysnmp's raw `str()` on the same bytes
  is unreadable control characters. Both backends now route an
  `OctetString` value through the same function, `backends.render_octets`:
  decoded ASCII text when every byte is printable, colon-separated
  lowercase hex otherwise. Neither backend trusts its own tool's default
  for this type any more.
- An OID-valued object (`sysObjectID`, for instance) loses net-snmp's
  leading dot on the way out, matching pysnmp's own `str()`.

```
>>> PysnmpBackend("127.0.0.1", 11161, creds).walk("1.3.6.1.2.1.2.2.1.2") == \
...     SubprocessBackend("127.0.0.1", 11161, creds).walk("1.3.6.1.2.1.2.2.1.2")
True
```

`tests/test_lib_python.py`'s `BothBackendsAgreeTests` asserts this for a
walk, a single `get()`, a MIB-support probe, and a walk past the end of
the agent's tree. `BothBackendsAgreeAcrossSmiTypesTests` widens the check
to one cited object per SMI type this pinning covers: a non-printable
`OctetString` (`ifPhysAddress`), an enumerated `INTEGER`
(`ifAdminStatus`), a `TimeTicks` (`sysUpTime`), an OID-valued object
(`sysObjectID`), and an empty string (`entPhysicalSerialNum`), each
against its own pinned expected value, so a coincidental agreement on the
wrong value cannot pass silently.

**A walk past the end of the agent's tree returns no rows, from either
backend (decision 59).** Ask `snmpbulkwalk` to walk an OID with nothing
beneath it anywhere in the whole MIB, and it does not return an empty
result: it returns net-snmp's own "no more variables" text as data, once
per requested repetition, each row carrying the OID you asked for instead
of anything real. `CISCO-STACKWISE-MIB::cswSwitchMacAddress`
(`1.3.6.1.4.1.9.9.500.1.2.1.1.7`, cited in `reference/oids.csv`) is the
lexicographically last populated column in this repository's fixture, with
only two instances (`.1000`, `.2000`); asking for an instance number past
those has nothing left anywhere in the whole tree:

```
$ MIBS="" snmpbulkwalk -v2c -c public -Oqnet 127.0.0.1:11161 1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999
.1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999 No more variables left in this MIB View (It is past the end of the MIB tree)
... (ten lines, identical)
```

A caller counting rows reads that as ten interfaces, or ten anything,
that do not exist. The fix is not matching that one message string:
`backends.is_strict_descendant(prefix, oid)` rejects any row whose OID is
not a proper descendant of the requested prefix, which is true of every
one of those fake rows (their OID equals the prefix itself, not something
beneath it) regardless of the exact wording a given net-snmp build uses
for "past the end". Both backends apply the same check.

```python
>>> backend.walk("1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999")
[]
```

**SNMPv3 note.** The offline lab is seeded with a v1/v2c-only fixture and
has no SNMPv3 user configured (`docs/08`), so the `authPriv` code paths
above (`resolve_auth_protocol`/`resolve_priv_protocol`, `UsmUserData`
construction, and `SubprocessBackend`'s `snmp.conf` directive building and
non-secret argument list) are exercised by `tests/test_lib_python.py` as
unit tests against real `pysnmp` objects and real, directly-inspected
argument lists and directive lines, not by a live walk against the lab.
Against a real switch configured per `docs/04`, the same
`Credentials(version="v3", ...)` object drives both backends the same way
the v2c examples above do.

## Installing on RHEL

Stock RHEL 9 ships Python 3.9; `pysnmp` needs 3.10 or newer (decision 18).
The documented path installs a parallel interpreter rather than replacing
the system one:

```
sudo dnf install python3.12 python3.12-pip
python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

This was executed end to end against a RHEL 9 container image, not just
listed: `pysnmp==7.1.29`, `pysmi==2.0.0`, `pyasn1==0.6.4` installed clean,
and every symbol this lesson imports resolved from
`pysnmp.hlapi.v3arch.asyncio`. `docs/09-installing-on-rhel.md`, owned by a
later slice, covers the full install path including `net-snmp-utils` for
`SubprocessBackend`; the interpreter gap above is the one fact from that
document this lesson depends on directly.

If installing even a parallel interpreter is not on the table, that is
exactly the case `SubprocessBackend` exists for: it runs on the stock
Python that ships with RHEL, since it never imports `pysnmp` at all.
