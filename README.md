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
