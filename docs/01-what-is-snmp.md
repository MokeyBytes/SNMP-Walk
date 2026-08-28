# What is SNMP

SNMP is a request/response protocol for reading (and, though this repo never
does it, writing) values out of a running device, between two roles that
exchange the messages:

- The **agent** runs on the device, the switch, and answers queries about
  itself.
- The **manager** is the thing asking, which for every example in this repo
  is a command you type or a script you run.

Both read the same **MIB** (Management Information Base), the schema that
tells them what a given value means. [`docs/02-what-is-a-mib.md`](02-what-is-a-mib.md)
covers it in full.

The agent listens on UDP port 161. A separate role, the trap receiver,
listens on UDP port 162 for unsolicited notifications the agent sends on its
own initiative. Both assignments come from RFC 1157 §4 ("A protocol entity
receives messages at UDP port 161... Messages which report traps should be
received on UDP port 162") and are confirmed independently by IANA's Service
Names and Port Numbers registry. This repo never touches port 162: traps
and informs are out of scope, by design. See the README for why.

## Three versions, and why v2c is not v2

**SNMPv1** (RFC 1157) is the original protocol: five PDU types, and a
"community string" standing in for both a username and a password at once.

**SNMPv2c** looks like a successor but isn't quite one. SNMPv2's original
security model was party-based, specified across a now-superseded series
running from RFC 1441 through RFC 1452. RFC 1441 §2.6 defines the "SNMPv2
party" directly, as "a conceptual, virtual execution context whose
operation is restricted (for security or other purposes) to an
administratively defined subset of all possible operations of a particular
SNMPv2 entity." RFC 3411 §1.3, writing from the other side of that history,
lists among its own architecture's goals that it is "heavily based on
previous work, informally known as SNMPv2u and SNMPv2*, based in turn on
SNMPv2p," the same party-based line. That model never saw real industry
adoption. RFC 1901 kept the newer version's improved protocol operations:
GetBulk, 64-bit counters, richer error codes, defined across RFC 1902
through RFC 1908 and later obsoleted by RFC 2578, 2579, 2580, 3416, 3417
and 3418. What RFC 1901 changed was the security model underneath those
operations, swapping the abandoned party-based one for v1's plain community
string. RFC 1901 §3 names the result directly: "Use of this administrative
framework with SNMP Version 2 is commonly known as 'Community-based SNMPv2
(SNMPv2C)'." So v2c is v2's operations wearing v1's security, not a newer,
safer version of anything. Anyone who assumes "c" means "more current" has
the model backwards.

**SNMPv3** (RFC 3411 through RFC 3418) is the one that actually changes the
security story. RFC 3411 §1.3 states its architecture exists to enable
"secure SET support, which is considered the most important deficiency in
SNMPv1 and SNMPv2c." In other words, v3 exists specifically because neither
predecessor can be trusted with a write. The series splits cleanly by
concern. RFC 3412 handles message processing, RFC 3413 the applications,
RFC 3414 the User-based Security Model that provides authentication and
encryption, RFC 3415 the View-based Access Control Model that decides who
is allowed to see what, RFC 3416 the PDUs themselves, RFC 3417 the UDP
transport mapping, and RFC 3418 the SNMPv2-MIB that every agent implements
to describe itself. This repo uses v3 with authentication and encryption
(`authPriv`) as the default and shows v2c alongside it, because v2c is
still what most brownfield networks actually run.

## The PDU types

| PDU | Defined in | Notes |
|---|---|---|
| GetRequest | RFC 1157 §4.1.2; RFC 3416 §4.2.1 | Fetch a named OID exactly. |
| GetNextRequest | RFC 1157 §4.1.3; RFC 3416 §4.2.2 | Fetch whatever comes after a named OID. This is the walk primitive. |
| GetBulkRequest | RFC 3416 §4.2.3 | v2c and v3 only, no v1 equivalent. Many GetNexts in one round trip. |
| SetRequest | RFC 1157 §4.1.5; RFC 3416 §4.2.5 | Write. Out of scope for this repo. |
| Response | RFC 3416 §4.2.4 | Renamed from v1's GetResponse; now answers Get, GetNext, GetBulk and Set alike. |
| SNMPv2-Trap / InformRequest | RFC 3416 §4.2.6–§4.2.7 | Unsolicited notifications. Out of scope for this repo. |

## GETBULK, so `non-repeaters` and `max-repetitions` stop being magic numbers

A GetBulkRequest carries two fields most tutorials show without explaining:
`non-repeaters` and `max-repetitions`. RFC 3416 §4.2.3 states the mechanism
directly: "One variable binding in the Response-PDU is requested for the
first N variable bindings in the request and M variable bindings are
requested for each of the R remaining variable bindings in the request."

That sentence is the whole formula, spelled out: the total number of
variable bindings a GetBulkRequest asks for is

```
N + (M x R)
```

where `N` is the minimum of the `non-repeaters` field and the number of
variable bindings in the request, `M` is `max-repetitions`, and `R` is
however many OIDs in the request are left over once the first `N` are set
aside.

A single request can mix a scalar you want exactly once with a table you
want walked, and that is what `non-repeaters` is for. But a non-repeater
varbind does not get a plain GET on its first iteration. It gets the same
GetNext semantics every other varbind in the request gets. RFC 3416
§4.2.3's N > 0 branch, step (1), locates "the variable ... whose name is
the first lexicographic successor of the variable binding's name." That has
a consequence worth naming plainly: put `sysUpTime.0`, the instance, with
the trailing zero, into a request as a non-repeater, and the agent looks
for the successor of `sysUpTime.0` rather than its value, which is
`sysContact`'s own first instance. You get `sysContact.0` back, with
nothing in the response explaining why. To fetch `sysUpTime`'s value as a
non-repeater, name the object OID itself, `sysUpTime` without the `.0`;
GetNext on the bare object OID lands on that object's own first, and only,
instance. Everything after the non-repeating OIDs is a *repeater*: the
agent walks each one `max-repetitions` times.

## What a walk actually is

There is no "walk" PDU. A walk is a client-side loop: send GetNextRequest
(or GetBulkRequest, which is the same idea batched), read back the OID and
value the agent returns, and if that OID is still inside the subtree you
asked about, ask for the next one after it. Stop when it isn't. RFC 1157
§4.1.3.1 walks through exactly this, ending its worked example with "the
SNMP agent returns those objects that are next in the lexicographical
ordering of the known object names," once nothing further inside the table
remains to return.

Two things about that loop are worth being precise about.

**Ordering is lexicographic, and lexicographic means component-wise
numeric, not string comparison.** `1.3.6.1.2.1.2.2.1.2.9` sorts before
`1.3.6.1.2.1.2.2.1.2.10` because 9 is less than 10 as a number, even though
the string `"10"` would sort before the string `"9"` character by character.
This follows from how the two RFCs define the terms, not just from how
every implementation happens to behave: RFC 2578 §3.5 defines an OBJECT
IDENTIFIER value as "an ordered list of non-negative numbers," and RFC 3416
§4.2.2 walks GetNextRequest through a "lexicographically ordered list of
the names." Ordering a list of numbers lexicographically is component-wise
numeric comparison by definition, so the 9-before-10 rule is not a
convention every implementation happens to share. It is what the two
definitions add up to.

**The stop signal differs by version.** SNMPv1 has no dedicated "you've run
off the end" value; RFC 1157 §4.1.2–§4.1.3 uses the `noSuchName` error for
that case, among others. SNMPv2c and v3 replace it with a purpose-built
exception value: RFC 3416 §3 defines the VarBind's value as a CHOICE that
can be `noSuchObject`, `noSuchInstance`, or `endOfMibView`. It is
`endOfMibView` specifically that means "there is no lexicographic successor,
stop here." Every walking loop in this repo watches for `endOfMibView` on
v2c and v3, and would need to watch for `noSuchName` if it ever spoke v1,
which it does not.

## Security, plainly

v1 and v2c authentication is the community string, and RFC 1157 §3.2.5 does
not merely tolerate a weak scheme, it names it: "trivial authentication."
The community string travels in cleartext on the wire and in cleartext in
every config file that holds it. There is no encryption, and there is no
per-user identity. Every user of a given community string looks identical
to the agent.

SNMPv3's User-based Security Model (RFC 3414) replaces that with a real
per-user credential: an authentication protocol (HMAC-MD5-96 or
HMAC-SHA-96, RFC 3414 §6–§7) proves who is asking, and a privacy protocol
(CBC-DES in the base RFC, with AES additions defined elsewhere) encrypts the
payload so a sniffer on the wire sees ciphertext, not a value. RFC 3415
§2.2 and RFC 3411 §3.4.3 both name the same three security levels:
`noAuthNoPriv`, `authNoPriv`, and `authPriv`. RFC 3411 §5 defines them
formally as the `SnmpSecurityLevel` textual convention. This repo's
examples default to `authPriv`.

Authentication answers "who are you." It does not answer "what are you
allowed to see." That is the View-based Access Control Model (RFC 3415): a
group, a context, and a security level together select a MIB view, an
included or excluded set of subtrees, and RFC 3415 §3's `isAccessAllowed`
procedure is what actually decides whether a given request is honoured.
VACM is the mechanism that turns "an SNMPv3 user" into "a genuinely
read-only account," and [`docs/04-configuring-the-switch.md`](04-configuring-the-switch.md)
shows it built on the switch side.

## The switch sets the algorithm ceiling, not your workstation

USM names the algorithms; it does not guarantee both ends of a conversation
support the same ones. Verified directly against this repo's target
platform: a current RHEL workstation's net-snmp offers SHA-512 for
authentication and AES-256 for privacy, and it is tempting to assume the
strongest options it offers are the ones to use. They are not available
here, because the Catalyst 9300's own `snmp-server user` syntax only accepts
`md5 | sha` for authentication (SHA-1, not any SHA-2 variant) and
`des | 3des | aes {128 | 192 | 256}` for privacy, where the 192- and
256-bit options use a Cisco key-localisation scheme the standard client
implements differently, which breaks interoperability in practice even
though both sides claim to support AES-256. The interoperable choice
against this platform is SHA-1 authentication with AES-128 privacy, not
because it is the strongest pairing either side can do, but because it is
the strongest pairing the switch can do, and the switch is always the
limiting side of that negotiation.

## SNMP runs over UDP

RFC 3417 defines the UDP transport mapping for SNMP messages: serialisation
and the port numbers. The lossiness this creates for a walk is not left to
be inferred from what UDP generally does. RFC 3416 §2.4 states it directly:
"the exchange of SNMP messages requires only an unreliable datagram
service, with every message being entirely and independently contained in
a single transport datagram." There is no delivery guarantee under that, so
a walk that looks like one operation from the command line is really many
independent request/response exchanges, each of which can individually
time out. RFC 3416 §2.2, titled "Retransmission of Requests," assigns
retry responsibility explicitly: whether to retransmit "is at the
discretion of the application originating the request," not something the
protocol guarantees on its own. In practice this means a walk on a
congested or high-latency link fails or slows down one exchange at a time,
well before anything else on that link shows a problem, and whichever tool
is doing the walking, whether that is net-snmp's own utilities or a script
in this repo, decides for itself whether and how to retry.
