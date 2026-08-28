# 5. Walking with net-snmp

This lesson is about the tools, not the protocol: [`docs/01-what-is-snmp.md`](01-what-is-snmp.md)
already covers what a walk is, the GETBULK formula, and why v2c is not v2. Here, that
theory turns into commands you actually run: which of net-snmp's four client programs to
reach for, the flags worth knowing, and the shared shell library every later script in this
repository sources so none of it repeats this work. Every example below runs against
[the offline lab](08-the-offline-lab.md), and every OID it prints is cited in
`reference/oids.csv`; that citation table, not this lesson, is the source of truth for what
each object means. This lesson also doesn't cover installing net-snmp itself
([`docs/09-installing-on-rhel.md`](09-installing-on-rhel.md)), configuring the switch to
answer at all ([`docs/04-configuring-the-switch.md`](04-configuring-the-switch.md)), or
loading MIB files so OIDs resolve to names ([`docs/07-mibs-on-your-workstation.md`](07-mibs-on-your-workstation.md)):
every walk below runs without one, because `IF-MIB` and `SNMPv2-MIB` ship with net-snmp
itself.

All output below came from `lab/lab.sh up` and a real `snmpwalk`, not a transcript.
**[SIMULATED]** on a line means exactly what it says throughout this repository: the value
came from the lab's invented fixture, not from a Catalyst 9300.

## The four client tools, and when to reach for each

| Tool | PDU underneath | Use it for |
|---|---|---|
| `snmpget` | GetRequest | One exact OID, instance suffix and all (`.0` for a scalar). Fails outright if the instance doesn't exist, rather than finding the next thing. |
| `snmpgetnext` | GetNextRequest | One hop: whatever comes lexicographically after the OID you gave. Rarely reached for directly; it's the primitive the next two build on. |
| `snmpwalk` | Repeated GetNextRequest | Walk a subtree one round trip per row. Always available, even against an SNMPv1-only agent (which this repository never targets, but the tool doesn't care). |
| `snmpbulkwalk` | GetBulkRequest | Walk a subtree several rows per round trip. v2c and v3 only; `snmpbulkwalk -v 1 ...` is a hard error, because GetBulkRequest doesn't exist in RFC 1157. Prefer this over `snmpwalk` against a switch, for the reason in the next section. |
| `snmptable` | GetNextRequest/GetBulkRequest, formatted | The same walk as the two above, rendered as a table: one row per index, one column per object. Good for a human reading a terminal, not for a script parsing output. |

A single value:

```
$ snmpget -v2c -c public -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
Cisco IOS-XE Software, Catalyst 9300 Stack (2 members), Catalyst L3 Switch Software
(CAT9K_IOSXE), Version 17.12.4, RELEASE SOFTWARE (fc3), Copyright (c) 1986-2025 by Cisco
Systems, Inc. [SIMULATED - snmpsim fixture, not a hardware capture]
```

The same subtree, walked two ways, returning identical rows:

```
$ snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
IF-MIB::ifDescr.1 = STRING: GigabitEthernet1/0/1
IF-MIB::ifDescr.2 = STRING: GigabitEthernet1/0/2
...
IF-MIB::ifDescr.22 = STRING: Vlan1

$ snmpbulkwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
IF-MIB::ifDescr.1 = STRING: GigabitEthernet1/0/1
IF-MIB::ifDescr.2 = STRING: GigabitEthernet1/0/2
...
IF-MIB::ifDescr.22 = STRING: Vlan1
```
*(22 rows, [SIMULATED] throughout; middle rows elided here for length, not in the real
output.)*

`snmptable` renders `ifTable` the same data comes from, as columns:

```
$ snmptable -v2c -c public 127.0.0.1:11161 IF-MIB::ifTable
SNMP table: IF-MIB::ifTable

 ifIndex               ifDescr        ifType ifMtu    ifSpeed  ifAdminStatus ifOperStatus ...
       1  GigabitEthernet1/0/1 ethernetCsmacd  1500 1000000000            up           up ...
       2  GigabitEthernet1/0/2 ethernetCsmacd  1500 1000000000            up           up ...
```
*(columns elided for width; [SIMULATED].)* The `?` a real `snmptable` prints in some columns
above isn't a fixture defect: it means that column's object returned `noSuchInstance` for
that row, and `snmptable` shows a `?` rather than dropping the row. `ifInNUcastPkts` is a
real example: RFC 2863 marks it deprecated, and this fixture, matching that, doesn't
populate it.

## GetNext versus GetBulk, and why `-Cr` matters against a switch's control plane

`docs/01` derives the formula: a GetBulkRequest asks for `N + (M x R)` variable bindings,
where `M` is `max-repetitions`, set with `-Cr` (default 10). Each repeated OID in the
request gets walked up to `M` times in the *same* round trip, which is the entire reason
`snmpbulkwalk` is faster than `snmpwalk` on a table with many rows: fewer round trips for
the same data.

That's also the risk. A switch's control plane CPU, the same one answering your SNMP
request, is also running spanning tree, routing protocols, and everything else the box
does; it is not a dedicated SNMP appliance. A `max-repetitions` set too high asks the agent
to build one response covering many rows in a single reply, and an embedded agent can hit
its own response-size limit building it, which shows up to the client as a truncated or
failed request rather than a clean error naming the cause. Net-snmp's default of 10 is a
reasonable starting point; lowering it, not raising it, is the safer direction to move
against a switch, and it's a tuning knob worth having in reserve rather than something to
reach for by default. *(General guidance about embedded SNMP agents, not a measurement
against a Catalyst 9300 specifically; no C9300-specific packet-size or CPU-load data was
found in this effort's research. See `.capstan/effort/scout/net-snmp-tooling.md` §1.)*

```
$ snmpbulkwalk -v2c -c public -Cr5 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
```

fetches the same 22 rows as the default `-Cr10`, in three round trips of five apiece plus a
remainder instead of three of ten. On a table this small the difference is invisible; on a
table with thousands of rows against a busy switch, it's the difference between a walk that
finishes cleanly and one that doesn't.

One more failure shape belongs here, because it's the one `-Cr` can't fix. RFC 3416 assumes
GetNext always returns something lexicographically later than what came before; a
misbehaving agent that doesn't hold that invariant could otherwise make a walk loop forever.
`snmpbulkwalk` checks for it and aborts with `OID not increasing` rather than looping. `-Cc`
disables that check. Treat it as a last resort you reach for only after confirming the
non-monotonicity is genuinely benign, never as a default flag in a script: it exists to
trade away the one thing standing between a misbehaving agent and a walk that never
terminates.

## Bounding a walk to a subtree, so it stays a walk

`snmpwalk` and `snmpbulkwalk` both default to a specific OID, `.1.3.6.1.2.1` (`mib-2`), when
you don't give one. Against this repository's own small teaching fixture, that default
walk returns:

```
$ snmpwalk -v2c -c public 127.0.0.1:11161 | wc -l
    1417
$ snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2 | wc -l
      22
```

1,417 varbinds from a fixture describing 22 interfaces and a two-member stack. A real
Catalyst 9300 carrying real ARP tables, real MAC tables, and real interface counters returns
far more, all delivered in whatever the agent's own object ordering happens to be, mixed
together rather than organised by what you actually wanted. Every script in this repository
starts a walk at the specific table or object it needs, `ifDescr`'s own OID rather than
`mib-2`, both because a scoped walk finishes faster and because a script parsing the output
should not have to skip past everything the agent happens to also implement.

`-CE OID` bounds the other end explicitly, stopping the walk before it reaches a given OID
even if the same subtree continues past it:

```
$ snmpwalk -v2c -c public -CE 1.3.6.1.2.1.2.2.1.2.10 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
IF-MIB::ifDescr.1 = STRING: GigabitEthernet1/0/1
...
IF-MIB::ifDescr.9 = STRING: GigabitEthernet2/0/1
```

Nine rows, not twenty-two: the walk stopped the moment it would have reached
`ifDescr.10`. `-Ci` does the opposite at the start: it includes the given starting OID
itself in the walk, if it happens to be a valid leaf, rather than always treating it as an
exclusive lower bound.

## The output flags worth knowing, and the one combination safe for a script

`-O` takes a string of single-letter sub-flags. A handful matter often enough to know by
name:

| Flag | Effect |
|---|---|
| `-On` | Numeric OIDs, no name resolution. |
| `-Oq` | Drop the `=` and the type tag from each line. |
| `-Ov` | Print the value only, no OID at all. |
| `-Os` | Print only the last symbolic element of the OID (`ifDescr.1`, not the full module-qualified name). |
| `-Oa` | Force strings to print as ASCII even without a `DISPLAY-HINT`. |
| `-Ox` | Print string values as hex instead. |
| `-Ot` | Print `TimeTicks` as a raw integer rather than `DD:HH:MM:SS.ss`. |

The same value, three ways:

```
$ snmpget -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
SNMPv2-MIB::sysDescr.0 = STRING: Cisco IOS-XE Software, ... [SIMULATED]

$ snmpget -v2c -c public -Onq 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
.1.3.6.1.2.1.1.1.0 Cisco IOS-XE Software, ... [SIMULATED]

$ snmpget -v2c -c public -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
Cisco IOS-XE Software, ... [SIMULATED]
```

**`-Onq` is the combination worth defaulting to in a script.** Numeric OIDs (`-On`) mean
the output never depends on which MIB files happen to be installed on the machine running
the script, the concern [`docs/07`](07-mibs-on-your-workstation.md) covers in full; quick
print (`-q`) drops the `=` and type tag, giving one predictable `<oid> <value>` shape to
split on. `lib/snmp_common.sh`'s own `snmp_probe_mib`, covered below, uses exactly this
combination for that reason. `-Oqv` (value only, no OID) is the right choice specifically
for a single `snmpget` where the OID is already known and only the value is wanted, which is
why the credentials walkthrough below uses it.

## Timeouts and retries: `-t` and `-r`

Defaults are `-t 1` (one second) and `-r 5` (five retries), for six attempts total. Verified
directly against an address nothing answers on:

```
$ time snmpget -v2c -c public 127.0.0.1:19999 1.3.6.1.2.1.1.1.0
Timeout: No Response from 127.0.0.1:19999.
...  6.05s total
```

Six seconds, flat, not backing off exponentially: six one-second attempts. That's the worst
case for one lost exchange, and a walk is many exchanges, so a script bounding its own
runtime should lower `-t`/`-r` deliberately for scenarios where a fast, wrong answer beats a
slow, right one, rather than trip over the defaults by accident. `lib/snmp_common.sh`'s
`snmp_probe_mib` defaults to `-t 2 -r 1` for exactly this reason: probing whether a MIB is
implemented should fail fast, not spend six seconds finding out.

## The shared library: `lib/snmp_common.sh`

Every script from here on sources one file:

```bash
. lib/snmp_common.sh
```

It gives four things, all demonstrated below against the lab.

### 1. Credentials read from a file, never the command line

A community string or a v3 passphrase on a command line lands in shell history for as long
as that history file exists. `snmp_load_credentials` reads them from a file instead, in a
small `KEY=VALUE` format shared with the Python toolkit (decision 51), parsed by hand rather
than sourced as shell, so a credentials file can set values but never run code. A line is a
comment only when `#` is its first non-blank character; `#` inside a value is kept literally,
so a secret that happens to contain one is never silently truncated. A key set twice just
takes the second value, the same as a shell variable assigned twice.

```
SNMP_VERSION=3
SNMP_SECURITY_LEVEL=authPriv
SNMP_USER=auditor
SNMP_AUTH_PROTOCOL=SHA
SNMP_AUTH_PASSPHRASE=...
SNMP_PRIV_PROTOCOL=AES
SNMP_PRIV_PASSPHRASE=...
SNMP_CONTEXT=
```

the SNMPv3 `authPriv` this repository documents as the default (see `docs/04`), or:

```
SNMP_VERSION=2c
SNMP_COMMUNITY=public
```

`SNMP_VERSION` also accepts `v2c`/`v3` (net-snmp's own `2c`/`3` is canonical), and the SHA-2
and AES-192/256 names also accept the unhyphenated spelling `SHA256`/`AES192` (net-snmp's own
hyphenated `SHA-256`/`AES-192` is canonical). `lib/snmp_credentials.example` ships as the
copy-and-fill template; every value in it is an unusable `REPLACE-WITH-...` placeholder, not a
working credential. `snmp_load_credentials` also refuses to read a file it cannot prove is
protected: a world-readable file outright, and a file whose permission mode it couldn't even
determine (decision 60: undetermined is refused, not waved through):

```
$ chmod 644 creds/audit.env
$ snmp_load_credentials creds/audit.env
snmp_load_credentials: refusing to read creds/audit.env: it is world-readable (mode 644).
  A community string or passphrase in this file is a secret; anyone else on
  this machine can read it. Fix it with: chmod o-r creds/audit.env
```

**Where the secret actually goes.** `snmp_build_args` turns whatever was loaded into
`SNMP_ARGS`, an array ready to splice into any net-snmp command. The community string
and both v3 passphrases are never placed in it, and never appear on any command line at all
(decision 57). Instead, `snmp_build_args` writes them into a freshly created `snmp.conf`
(directory mode 700, file mode 600, removed on exit or interrupt) and points `SNMPCONFPATH`
at it, exactly the mechanism net-snmp's own `snmp.conf(5)` documents for `defCommunity`,
`defAuthPassphrase` and `defPrivPassphrase`:

```bash
snmp_load_credentials creds/audit.env
snmp_build_args
snmpget "${SNMP_ARGS[@]}" -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
```

Run for real against the lab, credentials never touching the command line:

```
$ snmp_load_credentials creds/audit.env && snmp_build_args
$ snmpget "${SNMP_ARGS[@]}" -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
Cisco IOS-XE Software, Catalyst 9300 Stack (2 members), ... [SIMULATED]
```

**Why a config file instead of just avoiding `-c`/`-A`/`-X`.** The exposure this closes is
narrower than "anyone can see it," and it's worth being precise about what each route actually
leaks: a live `ps -ww -o command=` against a running net-snmp client shows a secret passed as
`-c`/`-A`/`-X` as **blanked**, because net-snmp overwrites its own `argv` while parsing options,
so the process-listing exposure most people picture doesn't actually happen here. What's
real: the secret **is** captured at `execve`, before that scrub runs, which is exactly what
execution auditing (RHEL's `auditd`, for instance) records; and the secret **is** printed by
`set -x`, in any script that enables it, whether or not that script meant to trace credentials.
Neither of those is stopped by "don't put it in a variable named `-c`": they're stopped by
the secret never being an argument at all. That's what the config-file route buys: nothing to
capture at `execve`, nothing for `set -x` to print, because there's no argument there.

### 2. Local client capability detection

The SNMP client on the machine running a script can be much older than the one on the
machine being audited. This repository's own build machine has net-snmp 5.6.2.1 (macOS's
bundled build), which offers only `MD5`/`SHA` for authentication and `DES`/`AES` for
privacy; the RHEL 8.10 image checked directly for this effort has 5.8, which adds the full
RFC 7860 `SHA-224` through `SHA-512` family and `AES-192`/`AES-256` (decision 20). A script
that hands an unsupported algorithm straight to `snmpwalk` gets that tool's own flag error,
which reads exactly like a rejected credential. `snmp_require_protocol KIND WANT` (`KIND` is
`auth` or `priv`) checks first, against the client's own `--help` text, so nothing is ever
sent:

```
$ snmp_require_protocol auth SHA-256
snmp_require_protocol: this machine's SNMP client (NET-SNMP version: 5.6.2.1) does not
support authentication protocol 'SHA-256'.
  It offers: MD5 SHA.
  This is a limitation of the client on THIS machine, not a rejected credential:
  no request was sent. Pick one of the algorithms above, or run this against a
  newer net-snmp build.
```

`snmp_build_args` calls this automatically, for both `auth` and `priv`, whenever the loaded
credentials need `authNoPriv` or `authPriv`, and returns a distinct status, `2`, specifically
for this case, so a caller can tell "the client can't do this" apart from "the credentials
file is missing a field."

### 3. MIB support probing (decision 16)

`reference/mib-support-notes.md` is the evidence for the principle this function
implements: no published support list, Cisco's included, is authoritative for what a given
agent actually answers. `snmp_probe_mib AGENT BASE_OID` runs a small, bounded
`snmpbulkwalk -Onq` of a MIB's base OID and reports one of four outcomes, never a silent
empty table:

```
$ snmp_probe_mib 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2         # ifDescr: implemented
supported

$ snmp_probe_mib 127.0.0.1:11161 1.3.6.1.2.1.17.7.1.4.3.1.1  # dot1qVlanStaticName: cited, not populated here
unsupported

$ snmp_probe_mib 127.0.0.1:19999 1.3.6.1.2.1.2.2.1.2         # nothing listening on this port
unreachable
```

`unsupported` and `unreachable` are deliberately different outcomes with different exit
statuses (1 and 2). An agent that isn't there at all and a MIB the agent genuinely doesn't
implement produce different symptoms and call for different next steps; collapsing them
into one "no data" result would erase that distinction right when a script most needs it. A
fourth outcome, `denied` (exit 3), covers an agent that answered but declined to authorize
the request (a VACM view or ACL rejection): that isn't "no answer at all" either, so folding
it into `unreachable` would erase the same distinction from the other side. The judgment is
made on the underlying `snmpbulkwalk`'s stdout alone; its stderr is inspected separately, so a
MIB-loading complaint written there (an unresolvable module named in `$MIBS`, say) can't be
mistaken for a real answer. One honest limitation worth knowing: from a poller's perspective,
"this MIB is not implemented" and "this table is implemented but happens to have zero rows
right now" (an access port with no CDP or LLDP neighbour heard, say) look identical, because
both return nothing under the subtree. RFC 3418 §4.1's `sysORTable` does let an agent
advertise which MIB modules it has compiled in, but that's a statement about the agent's
software, not about what a given subtree currently holds, and populating it accurately is up
to the agent's own implementation; it doesn't resolve this specific ambiguity, so
`snmp_probe_mib` reports both the same way, honestly, rather than guessing which one is true.

### 4. Error translation

`snmp_translate_error` turns net-snmp's own output text into one of a fixed set of
diagnosis codes; `snmp_explain_error` turns a code into a plain-English explanation. Two of
the seven are the pair readers most often confuse:

- **`No Such Object`** means the OID itself is not a registered object on this agent at
  all: the wrong MIB, the wrong branch, or a typo. Reproducing this live against this
  repository's own lab turns out to be impossible: the simulator answers every absent OID
  with `No Such Instance`, never `No Such Object`, on a plain `GET`. The text below is
  net-snmp's documented message text; unlike `oid_not_increasing` below, it has not been
  independently re-verified against net-snmp's own C source or binary in this round, so treat
  it as documented rather than confirmed.
- **`No Such Instance`** means the object is real, but this particular instance of it
  isn't: most often a `GET` on a scalar missing its trailing `.0`, or a table index that was
  never assigned. Captured live, against the lab:

  ```
  $ snmpget -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
  IF-MIB::ifDescr = No Such Instance currently exists at this OID
  ```

  (`ifDescr` with no trailing index is exactly the mistake this message describes: a table
  column queried without an instance suffix.)

The other five, and where each came from:

| net-snmp text | Diagnosis code | Source |
|---|---|---|
| `Timeout: No Response from ...` | `timeout` | Captured live against the lab, using a port nothing listens on. |
| `No Such Object available on this agent at this OID` | `no_such_object` | Documented, per above; not reproducible against this simulator. |
| `No Such Instance currently exists at this OID` | `no_such_instance` | Captured live, per above. |
| `Reason: authorizationError (access denied to that object)` | `authorization_error` | Documented; this lab's simulator has no VACM/ACL enforcement to reproduce it against. |
| `Unknown user name` | `unknown_user_name` | Captured live: a v3 `snmpget` against the lab, which ships with no SNMPv3 USM user configured at all. |
| `Authentication failure (incorrect password, community or key)` | `authentication_failure` | Documented; needs a configured v3 user to get wrong, which this lab doesn't have (see above). |
| `Error: OID not increasing: ... >= ...` | `oid_not_increasing` | Confirmed directly against this machine's own `snmpbulkwalk` binary via `strings` (decision 42): the prefix is `Error:`, not `snmpbulkwalk:`, and the relation is `>=`, not `<=`. This lab's fixture answers in order, so the check itself never trips live against it. |

```
$ snmp_translate_error "IF-MIB::ifDescr = No Such Instance currently exists at this OID"
no_such_instance
$ snmp_explain_error no_such_instance
The object itself is real, but this instance of it isn't: most often a GET on a scalar
missing its trailing .0, or a table column queried with an index that was never assigned or
no longer exists. Different from no_such_object, above: the object is registered, just not
this row.
```

## Trying it yourself

```
lab/lab.sh up
snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.2.2.1.2
. lib/snmp_common.sh
cp lib/snmp_credentials.example /tmp/creds.env && chmod 600 /tmp/creds.env
# the lab ships no SNMPv3 user, so comment out the example's active v3 block
# and uncomment its v2c block instead, setting SNMP_COMMUNITY=public, then:
snmp_load_credentials /tmp/creds.env && snmp_build_args
snmpget "${SNMP_ARGS[@]}" -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0
lab/lab.sh down
```

`tests/test_lib_bash.sh` runs every example above as an actual assertion, against a
freshly started copy of the same lab, and is the seam this lesson is verified against.
