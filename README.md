# SNMP Walk

A course and a cookbook for auditing Cisco Catalyst 9300 switches over SNMP,
from what the protocol is through to two production-quality audits you can
point at your own estate: a per-port audit and a physical-inventory audit.
Every OID this repo prints carries a citation to an RFC or to Cisco's own
MIB source, and every claim it cannot verify is labelled unverified rather
than smoothed over.

## Who this is for

This is for network administrators and network engineers who have been asked to pull
port state, VLAN membership, PoE draw, or hardware inventory off a switch
over SNMP, and who are tired of tutorials that are stale, unverifiable, or
confidently wrong about the specifics. It targets Cisco Catalyst 9300
switches on IOS-XE 17.x, from a RHEL workstation or jump box.

## SNMP, MIBs, and OIDs, in five minutes

The rest of this section is the version that makes the lessons below make
sense; [`docs/01`](docs/01-what-is-snmp.md) through
[`docs/03`](docs/03-reading-oids-and-tables.md) work through all of it in
full, cited to the RFCs that define it.

**SNMP is a request/response protocol between three roles.** The **agent**
runs on the device (the switch) and answers queries about itself. The
**manager** is whatever asks: a command you type, or a script in this repo.
The **MIB** is the schema both sides read the same way, telling them what a
given value means. The agent listens on UDP port 161. A walk is not a
distinct operation the protocol defines; it is a client-side loop of
GetNextRequest (or GetBulkRequest, the same idea batched), reading back
whatever OID and value comes next in the tree, until the agent signals
there's nothing further.

**A MIB is a schema, not a database.** A MIB module is a text file that
declares what objects exist, what type each holds, whether it can be read
or written, and where it sits in one shared, tree-shaped namespace every
module hangs off. Every object's identity is a dotted sequence of
non-negative integers, an OID: `1.3.6.1.2.1` is `mib-2`, the IETF-standard
branch every RFC-defined object in this repo lives under; `1.3.6.1.4.1.9`
is Cisco's own vendor branch, IANA's Private Enterprise Numbers registry
having assigned Cisco the number 9. `sysUpTime`, defined in RFC 3418, is
one such object: `1.3.6.1.2.1.1.3`.

**An OID names an object; an instance is that OID plus an index.** A scalar
object (one that has exactly one value, ever) takes its own OID with a
trailing `.0` appended: `sysUpTime`'s one value lives at
`1.3.6.1.2.1.1.3.0`. A table column can have any number of instances, one
per row, and the suffix that picks out a given row is built from that
row's own index. `ifDescr` (`1.3.6.1.2.1.2.2.1.2`, RFC 2863) is a table
column: interface 9's description lives at `1.3.6.1.2.1.2.2.1.2.9`, and
interface 10's at `1.3.6.1.2.1.2.2.1.2.10`. Those instances sort
component-wise numerically, not as text, so `...1.2.9` sorts before
`...1.2.10` even though the character `"1"` sorts before `"9"`, which is
exactly the ordering a walk relies on to know when it has reached the end
of a table. [`docs/03`](docs/03-reading-oids-and-tables.md) works a full
worked example, decoding a MAC address into the six index arcs a table row
actually stores it as.

## Where to start

Read front to back if you are new to SNMP, or jump straight to whichever
piece answers your question today:

1. [`docs/01-what-is-snmp.md`](docs/01-what-is-snmp.md): the protocol, versions, PDUs, walking, security.
2. [`docs/02-what-is-a-mib.md`](docs/02-what-is-a-mib.md): MIBs as schema, the OID tree, and where to actually get one in 2026.
3. [`docs/03-reading-oids-and-tables.md`](docs/03-reading-oids-and-tables.md): decoding an instance OID by hand, including a worked MAC address.
4. [`docs/04-configuring-the-switch.md`](docs/04-configuring-the-switch.md): read-only v2c and v3 on the switch itself.
5. [`docs/09-installing-on-rhel.md`](docs/09-installing-on-rhel.md): installing net-snmp itself, `dnf` and the rest, before the walkthroughs below assume it is already on your box.
6. [`docs/05-walking-with-net-snmp.md`](docs/05-walking-with-net-snmp.md) and [`docs/06-walking-with-python.md`](docs/06-walking-with-python.md): the two toolkits, bash and Python.
7. [`docs/08-the-offline-lab.md`](docs/08-the-offline-lab.md): everything above runs against a local simulator, no physical switch required.
8. [`scripts/`](scripts/): the port audit and inventory audit, in bash and Python, producing identical output.
9. [`use-cases/`](use-cases/): a flat cookbook of shorter recipes, one operational question each.

## Where SNMP fits today

SNMP polling is not the newest way to get telemetry off a device. Most
current platforms also speak some form of model-driven telemetry, streaming
structured data over gNMI or a comparable push mechanism instead of waiting
to be asked. That does not make SNMP obsolete. Plenty of Cisco gear in
production, including hardware bought long before gNMI existed, only ever
learned to speak SNMP, and for an audit run on demand rather than a
continuous stream, a poll is the simpler tool regardless. This repo teaches
polling, not streaming, and stays there deliberately.

Traps and informs are out of scope, on purpose. This repo is read-only
polling from the manager's side, never the agent pushing an unsolicited
notification. If you need trap or inform coverage, this is not that repo.

## What this repo does not do

- No SNMP `SET`. Every script here reads; nothing here writes to a device.
- No traps, no informs. Polling only, see above.
- No monitoring-platform integration (LibreNMS, Zabbix, SolarWinds, or
  similar). The scripts are meant to be read and lifted into your own
  tooling, not run as a platform themselves.
- No vendors besides Cisco, and no Cisco operating system besides IOS-XE.
- No vendored Cisco MIB files. Cisco's public MIB mirror carries no licence
  file, so this repo ships a fetch script instead of copies. See
  [`docs/02-what-is-a-mib.md`](docs/02-what-is-a-mib.md).
- No sample output claimed as a capture from real hardware. No physical
  switch was available while building this; every script is verified
  against a local SNMP simulator, and every sample output says so.

## License

MIT. See [`LICENSE`](LICENSE).
