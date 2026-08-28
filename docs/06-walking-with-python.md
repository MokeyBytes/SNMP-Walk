# Walking with Python

This lesson covers `lib/snmpaudit`, the Python counterpart to the bash toolkit
in `lib/snmp_common.sh`: the same four capabilities — credentials from a
file, capability detection, MIB support probing, and error translation —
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
camelCase `hlapi` entirely — there is no version compatibility shim, and
there will not be one, because the maintainers moved to an asyncio-only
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

## Walking: a gotcha `walk_cmd` will not warn you about

`walk_cmd` takes one `ObjectType` and yields `varBinds` until it decides to
stop. The natural assumption — it stops once the results leave the OID you
asked for, the way `snmpbulkwalk` does by default — is wrong. Left at its
own default, `walk_cmd` keeps going until it hits `endOfMibView`, which
means the end of everything the agent has, not the end of the table you
asked about:

```python
rows = []
async for error_indication, error_status, error_index, var_binds in walk_cmd(
    engine, CommunityData("public", mpModel=1), target, ContextData(),
    ObjectType(ObjectIdentity("1.3.6.1.2.1.2.2.1.2")),  # IF-MIB::ifDescr
):
    rows.extend(var_binds)
```

Against the lab, `IF-MIB::ifDescr` has 22 rows, one per interface. This
loop returns 1,638 — every remaining object in the fixture, because
nothing told `walk_cmd` to stop at the `ifDescr` boundary. The option that
does is `lexicographicMode=False`, documented in pysnmp's own signature as
stopping "when all response MIB variables leave the scope of initial MIB
variables in `varBinds`" — the walk you actually wanted:

```python
async for error_indication, error_status, error_index, var_binds in walk_cmd(
    engine, CommunityData("public", mpModel=1), target, ContextData(),
    ObjectType(ObjectIdentity("1.3.6.1.2.1.2.2.1.2")),
    lexicographicMode=False,
):
    ...
```

`lib.snmpaudit.backends.pysnmp_backend.PysnmpBackend.walk()` always passes
`lexicographicMode=False`, which is also what makes its output match
`SubprocessBackend`'s: `snmpbulkwalk` stops at the subtree boundary by
default, and now so does this.

```python
rows = backend.walk("1.3.6.1.2.1.2.2.1.2")
```

```
>>> len(rows), rows[0]
(22, Row(oid='1.3.6.1.2.1.2.2.1.2.1', value='GigabitEthernet1/0/1'))
```

## Credentials from a file, never a literal or the command line

`lib.snmpaudit.credentials` reads a flat `KEY=VALUE` file — the `.env`
shape this repository's own `.gitignore` already assumes (`.env` and
`*.env` are ignored; `*.env.example` is kept) — never a command-line flag,
so a community string or SNMPv3 passphrase never lands in shell history or
another user's `ps` output.

SNMPv2c:

```
SNMP_VERSION=v2c
SNMP_COMMUNITY=public
```

SNMPv3 `authPriv`:

```
SNMP_VERSION=v3
SNMP_USERNAME=auditor
SNMP_AUTH_PROTOCOL=SHA
SNMP_AUTH_PASSWORD=<passphrase>
SNMP_PRIV_PROTOCOL=AES128
SNMP_PRIV_PASSWORD=<passphrase>
```

`SNMP_CONTEXT` is optional and blank by default. `security_level` is never
read from the file directly — it is derived from which secrets are
present, so a file cannot claim `authPriv` while leaving a passphrase out:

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
wants to validate a credentials file up front. `SubprocessBackend` does
the equivalent lookup against net-snmp's own `-a`/`-x` token spelling
(`SHA-256`, `AES-192`, and so on, per `snmpget --help`) instead, for the
same reason.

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
`Support.UNSUPPORTED` — conflating the two is exactly the failure decision
16 exists to prevent, and `tests/test_lib_python.py` asserts it directly.

## Error translation

`lib.snmpaudit.errors.diagnose()` takes whatever either backend hands it —
a `pysnmp.proto.errind.ErrorIndication` instance, or the stderr text one
of net-snmp's own tools printed — and returns a diagnosis instead of a
bare exception:

```
>>> errors.diagnose("Timeout: No Response from 127.0.0.1:11161.")
'No response before the timeout. This usually means the agent never saw a request it accepted: check that the agent is reachable, that the community string or SNMPv3 credentials in the credentials file are correct, and that no ACL or firewall between here and the agent is blocking the request.'
```

pysnmp's own indications are matched by class name (`WrongDigest`,
`DecryptionError`, `UnknownUserName`, and so on), not by their default
message text, since that text is a constructor default individual raises
can and do override. Anything not recognised keeps its own message
instead of being swallowed silently — an unmapped failure that still says
what happened beats a generic one that hides it.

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

Both backends return the same `Row` list for the same walk against the
lab:

```
>>> PysnmpBackend("127.0.0.1", 11161, creds).walk("1.3.6.1.2.1.2.2.1.2") == \
...     SubprocessBackend("127.0.0.1", 11161, creds).walk("1.3.6.1.2.1.2.2.1.2")
True
```

`tests/test_lib_python.py`'s `BothBackendsAgreeTests` asserts this for a
walk, a single `get()`, and a MIB-support probe, so a script can switch
backends without its output changing shape.

**SNMPv3 note.** The offline lab is seeded with a v1/v2c-only fixture and
has no SNMPv3 user configured (`docs/08`), so the `authPriv` code paths
above — `resolve_auth_protocol`/`resolve_priv_protocol`, `UsmUserData`
construction, and `SubprocessBackend`'s `-u`/`-l`/`-a`/`-x` argument
building — are exercised by `tests/test_lib_python.py` as unit tests
against real `pysnmp` objects and real argument lists, not by a live walk
against the lab. Against a real switch configured per `docs/04`, the same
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
