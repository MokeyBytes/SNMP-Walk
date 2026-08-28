# Reading OIDs and tables

Everything in [`docs/01`](01-what-is-snmp.md) and [`docs/02`](02-what-is-a-mib.md)
gets you to the point of recognising an OID. This document gets you to the
point of decoding one by hand, arc by arc, without a MIB browser, because
on a locked-down jump box, a MIB browser is not always an option.

## Scalars end in `.0`; table columns end in an index

A scalar object has exactly one instance, and by convention that instance's
OID is the object's own OID with `.0` appended. `sysUpTime` is
`1.3.6.1.2.1.1.3`; its value lives at `1.3.6.1.2.1.1.3.0`. There is nothing
to compute; every scalar in every MIB uses the same trailing `.0`.

A table column is different: it can have any number of instances, one per
row, and the OID suffix that picks out a given row's value is built from
that row's INDEX clause. `ifDescr` is `1.3.6.1.2.1.2.2.1.2`; the description
of the interface with `ifIndex` 9 is `1.3.6.1.2.1.2.2.1.2.9`, and the one
with `ifIndex` 10 is `1.3.6.1.2.1.2.2.1.2.10`. That is the same "9 sorts
before 10 numerically, not as text" rule from `docs/01`, and it applies to
every instance suffix in the tree.

## RFC 2578 §7.7: how an INDEX clause becomes an OID suffix

This is the part most tutorials skip, and it is the actual mechanism behind
every instance OID you will ever decode. RFC 2578 §7.7 gives an exact rule
per index type:

- **INTEGER**: one sub-identifier, the integer's own value. (Non-negative
  integers only; the rule has no representation for a negative one.)
- **Fixed-length OCTET STRING**: exactly `n` sub-identifiers, one per
  octet, where `n` is the string's fixed length. No length prefix is
  needed, because every implementation already knows `n` from the type.
  `MacAddress`, six octets, always, is the working example below.
- **Variable-length OCTET STRING, without `IMPLIED`**: n+1 sub-identifiers.
  One leading sub-identifier holds the string's length `n`, followed by
  `n` sub-identifiers, one per octet. The length has to be
  explicit here, because without it a decoder reading a variable-length
  field out of the middle of an OID would have no way to know where it
  ends. (This is often described loosely as "the length is implied by the
  type"; RFC 2578 does not use the word that way. The length is an
  explicit leading octet, and `IMPLIED` means something more specific,
  covered next.)
- **Variable-length OCTET STRING, with `IMPLIED`**: `n` sub-identifiers,
  the octets only, with the leading length dropped entirely. This only
  works because the decoder consumes the rest of the OID as the string, so
  RFC 2578 §7.7 restricts `IMPLIED` to three conditions: it can only be
  used on a variable-length syntax, it can only be applied to the last
  object in an INDEX clause, and it may not be used on a variable-length
  string object that might have a value of zero length, since a decoder
  consuming "whatever is left" cannot tell a zero-length string from no
  string at all. Put it anywhere else and a decoder reading the OID left to
  right would have no way to know where that field ends and the next index
  component begins.
- **IpAddress**: four sub-identifiers, the familiar dotted-quad octets in
  order. `192.168.1.1` as an index contributes exactly `.192.168.1.1`
  to the OID, no length prefix, because an IpAddress is always four octets.

## Worked decode: a MAC address becomes six decimal arcs

`dot1dTpFdbAddress`, the address column of BRIDGE-MIB's forwarding-database
table, is indexed by itself. RFC 4188's own text gives `dot1dTpFdbEntry`'s
INDEX as `{ dot1dTpFdbAddress }`, and its SYNTAX is `MacAddress`, a
fixed-length, 6-octet OCTET STRING. So by the fixed-length rule above, a MAC
address becomes exactly six sub-identifiers, one per octet, each octet
converted from hex to decimal.

Take `00:11:22:33:44:55`:

| Octet (hex) | `00` | `11` | `22` | `33` | `44` | `55` |
|---|---|---|---|---|---|---|
| Decimal | 0 | 17 | 34 | 51 | 68 | 85 |

`dot1dTpFdbAddress`'s own object OID is `1.3.6.1.2.1.17.4.3.1.1`. Append the
six decimal octets in order, and the instance OID for this exact MAC address
is:

```
1.3.6.1.2.1.17.4.3.1.1.0.17.34.51.68.85
```

The trailing `.0.17.34.51.68.85` is the whole address, encoded exactly as
RFC 2578 §7.7 says a fixed-length OCTET STRING index must be. Every other
column in the same row shares that suffix: `dot1dTpFdbPort`, the bridge port
this address was learned on, is `1.3.6.1.2.1.17.4.3.1.2`, so this address's
port value lives at `1.3.6.1.2.1.17.4.3.1.2.0.17.34.51.68.85`, the same six
arcs, with a different object OID in front of them.

## AUGMENTS: sharing an index without repeating it

A table doesn't always declare its own INDEX clause. `ifXTable`, IF-MIB's
extension table holding `ifName`, `ifHCInOctets`, `ifHCOutOctets` and the
other 64-bit and high-speed additions, uses AUGMENTS instead: RFC 2863 §6
declares `ifXEntry AUGMENTS { ifEntry }` directly. RFC 2578 §7.8 explains
what that buys: an augmenting row's columns "are identified according to the
INDEX clause of the base conceptual row" and exist with "the same semantics
as instances of subordinate columnar objects of the base conceptual row."

In practice: `ifName` (`1.3.6.1.2.1.31.1.1.1.1`) has no INDEX clause of its
own, because it doesn't need one. It reuses `ifEntry`'s, which is
`ifIndex`. The `ifName` value for interface 9 sits at
`1.3.6.1.2.1.31.1.1.1.1.9`, the exact same trailing `.9` that
`ifDescr.9` (`1.3.6.1.2.1.2.2.1.2.9`) and `ifAlias.9`
(`1.3.6.1.2.1.31.1.1.1.18.9`) use. That shared suffix is why an AUGMENTS
relationship matters practically: once you have an `ifIndex`, every AUGMENTS
table's columns for that same interface are one instance suffix away, no
separate join required.

## Counter32, Counter64, Gauge32, TimeTicks: why the wrap time matters

Four numeric base types, all defined directly in RFC 2578 §7.1:

- **Counter32** (§7.1.6): a non-negative integer that "monotonically
  increases until it reaches a maximum value of 2^32-1 (4294967295
  decimal), when it wraps around and starts increasing again from zero."
  It only ever goes up, and it wraps silently: there is no flag that says
  "this just rolled over," so a monitoring system that polls too
  infrequently just sees the counter go backwards and either misreads it or
  discards the sample.
- **Counter64** (§7.1.10): the same idea, but it wraps at `2^64-1`
  (18,446,744,073,709,551,615), which at any traffic rate a Catalyst 9300
  port will actually reach takes centuries, not seconds.
- **Gauge32** (§7.1.7): "may increase or decrease, but shall never exceed a
  maximum value, nor fall below a minimum value." `ifSpeed`
  (`1.3.6.1.2.1.2.2.1.5`) is one: it doesn't accumulate, it just reports a
  current figure, and it saturates at its maximum rather than wrapping.
- **TimeTicks** (§7.1.8): "the time, modulo 2^32 (4294967296 decimal), in
  hundredths of a second between two epochs." `sysUpTime`
  (`1.3.6.1.2.1.1.3`) is the canonical example: time since the SNMP
  subsystem last reinitialised, in centiseconds.

Here is why the 64-bit counters exist, derived rather than asserted. A
gigabit link running flat out moves 1,000,000,000 bits per second, which is
125,000,000 bytes per second. `ifInOctets` (`1.3.6.1.2.1.2.2.1.10`) is a
Counter32, so its ceiling is 4,294,967,295. Divide the ceiling by the
per-second rate:

```
4,294,967,295 / 125,000,000 ≈ 34.4
```

A 32-bit octet counter on a saturated gigabit port wraps in about 34 seconds.
Poll any less often than that and you cannot tell a genuine wrap from a
counter reset, which is exactly why RFC 2863 §3.1.6 mandates 64-bit octet
counters for any interface faster than 20,000,000 bits/second, up to
650,000,000 bits/second; at 650 Mbps and above, the mandate covers 64-bit
packet counters too. At exactly 20 Mbps, the RFC's own boundary, a 32-bit
counter still satisfies the requirement. That is what `ifHCInOctets`
(`1.3.6.1.2.1.31.1.1.1.6`) and
`ifHCOutOctets` (`1.3.6.1.2.1.31.1.1.1.10`) are: RFC 2863 documents
`ifHCInOctets` explicitly as "a 64-bit version of ifInOctets." Every script
in this repo reads the HC counters on any port that might plausibly run at
gigabit speeds, never the 32-bit ones.

`sysUpTime`'s wrap works the same way, just with a much longer fuse. It
counts hundredths of a second and wraps at `2^32`:

```
2^32 / 100 = 42,949,672.96 seconds
42,949,672.96 / 86,400 ≈ 497.1
```

`sysUpTime` wraps at about 497 days, a little over sixteen months. A switch
with, say, 600 days of uptime and no reload has already wrapped once: 600
days is past that ~497-day point, so its `sysUpTime` holds only the
remainder since the wrap, roughly 103 days' worth of centiseconds. That
reading is smaller than the switch's true 600-day uptime, and it can even
be smaller than the reading from a switch that has only been up 200 days
and hasn't wrapped at all, whose `sysUpTime` correctly shows the full 200
days. The number alone cannot tell you which switch has actually been
running longer, for exactly the same reason a Counter32 lies about traffic
on a saturated gigabit link: the number wrapped, and nothing in the value
itself says so.
