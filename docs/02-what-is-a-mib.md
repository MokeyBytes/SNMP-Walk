# What is a MIB

A MIB is a schema, not a database. A MIB module is a text file, written in a
dialect of ASN.1 called the Structure of Management Information (SMI), that
declares what objects exist, what type each one holds, whether it can be
read or written, and where it sits in a single, shared, tree-shaped
namespace. The agent is the database; the MIB is the document that tells you
how to read it.

## The parts of a module

A real MIB module is built from a small set of macros, standardised in
RFC 2578 (the current SMI, "SMIv2"). [RFC 4188](https://www.rfc-editor.org/rfc/rfc4188.txt),
BRIDGE-MIB, is a convenient one to reference throughout, since this repo
cites it directly for `dot1dTpFdbAddress`:

- **MODULE-IDENTITY** appears exactly once per module, and carries the
  module's own metadata: who maintains it, when it was last revised, and a
  free-text description. RFC 2578 §5.
- **IMPORTS** pulls in types and macros defined in other modules, so a
  module rarely stands alone. `dot1dTpFdbAddress`, for instance, imports the
  `MacAddress` textual convention rather than redefining it.
- **OBJECT-TYPE** declares one managed object. RFC 2578 §7 gives it five
  clauses that matter for reading a module cold:
  - **SYNTAX**, the object's type: an integer, a string, a counter, or an
    OBJECT IDENTIFIER, sometimes narrowed by a textual convention like
    `MacAddress` or `DisplayString`.
  - **MAX-ACCESS**, whether the object is `read-only`, `read-write`,
    `read-create`, `not-accessible` (index components that exist only to be
    part of another object's OID, never fetched directly), or
    `accessible-for-notify`.
  - **STATUS**: `current`, `deprecated`, or `obsolete`.
  - **DESCRIPTION**, the human-readable explanation, and in a well-written
    module this is where the caveats live.
  - **INDEX** (or its alternative, **AUGMENTS**; see
    [`docs/03-reading-oids-and-tables.md`](03-reading-oids-and-tables.md))
    names, for a table row, which columns compose the instance's OID suffix.
- **NOTIFICATION-TYPE** declares a trap or inform. This repo's scripts
  never send or receive one, but the macro is part of reading a module
  honestly, so it belongs in this list. RFC 2578 §8.
- **The conformance macros**, OBJECT-GROUP, NOTIFICATION-GROUP,
  MODULE-COMPLIANCE and AGENT-CAPABILITIES, defined in RFC 2580, state
  what a compliant implementation must support. Useful for knowing what a
  module's author expected to be optional, though as `mib-support-notes.md`
  covers below, a vendor's own compliance claims still need to be checked
  against the running agent.

SMIv2 superseded SMIv1 (RFC 1155), which used a coarser set of macros and no
`MODULE-IDENTITY`. TEXTUAL-CONVENTION (RFC 2579) is the mechanism SMIv2 adds
for naming a constrained or re-purposed base type for readability. RFC 2579
§1 states it is "used for the convenience of humans reading the MIB
module." `MacAddress` is a TEXTUAL-CONVENTION over a 6-octet OCTET STRING;
the base numeric types it builds on, Counter32, Counter64, Gauge32, and
TimeTicks, are themselves defined directly in RFC 2578 §7.1, not in RFC
2579.

## The OID tree, down to Cisco

Every object's identity is a dotted sequence of non-negative integers, and
every module hangs its objects off the same shared root. RFC 1155 §6 and RFC
2578 walk it down: `iso` is `1`, `iso.org` is `1.3`, `iso.org.dod` is
`1.3.6`, and `iso.org.dod.internet` is `1.3.6.1`. Below `internet`, two
branches matter for everything this repo does:

- `internet.mgmt` (`1.3.6.1.2`) is the IETF-standardised branch. RFC 1155
  §3.1.2 assigns it `{ mgmt 1 }` for the object identifying the initial
  Internet-standard MIB, which is `1.3.6.1.2.1`: `internet.mgmt.mib-2`,
  better known simply as `mib-2`. Everything this repo cites straight to an
  RFC, `SNMPv2-MIB`, `IF-MIB`, `BRIDGE-MIB`, and the rest, lives under that
  `mib-2` branch.
- `internet.private.enterprises` (`1.3.6.1.4.1`) holds vendor-specific
  objects, one numbered sub-branch per organisation. IANA's own Private
  Enterprise Numbers registry assigns entry `9` to `ciscoSystems`, so every
  Cisco-proprietary object in this repo, `CISCO-STACKWISE-MIB`,
  `CISCO-ENTITY-SENSOR-MIB`, and the rest, lives under `1.3.6.1.4.1.9`.

A scalar object's single value sits at the object's own OID with a trailing
`.0` appended; `sysUpTime` itself is `1.3.6.1.2.1.1.3`, and its one instance
is `1.3.6.1.2.1.1.3.0`.
[`docs/03-reading-oids-and-tables.md`](03-reading-oids-and-tables.md) covers
what a table column's instance suffix looks like instead.

## Where MIBs actually come from in 2026

Most tutorials still point at `ftp.cisco.com`. It does not exist any more:
Cisco decommissioned it on 15 October 2022. Two of Cisco's own web-based
replacements, the SNMP Object Navigator and the MIB Locator, now sit behind
a Cisco.com/Okta single sign-on login, so neither can be treated as an
anonymous, scriptable lookup path any more either.

What still works, and what `mibs/fetch-mibs.sh`
([`docs/07-mibs-on-your-workstation.md`](07-mibs-on-your-workstation.md))
actually pulls from, is Cisco's own GitHub mirror:
`github.com/cisco/cisco-mibs`. It is owned by the verified Cisco
organisation, its own README states it has been the source of record since
the FTP server's decommissioning, and every `.my` file in it is fetchable
directly over plain HTTPS from `raw.githubusercontent.com`, no login and no
JavaScript-rendered page to scrape. Its Catalyst 9300 support list lives at
`supportlists/cat9300/CAT9300.html` inside that same repository.

That list is worth reading, and worth distrusting at the same time. See
[`reference/mib-support-notes.md`](../reference/mib-support-notes.md) for
the full case: the list omits CDP and VTP support for the 9300 while
including both for the 9400 in the same product family, and its own body
text concedes that being on the list does not mean every object in a listed
MIB actually works. It is evidence, not proof, and every script in this
repository probes the agent rather than trusting a published list.
