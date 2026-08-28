# 10. Port audit

`scripts/port-audit.sh` and `scripts/port-audit.py` are the same tool in two
languages: one command, one row per switchport, against a Catalyst 9300.

```
$ cp lib/snmp_credentials.example creds.env && chmod 600 creds.env
# edit creds.env: comment out the v3 block, uncomment the v2c block, set
# SNMP_COMMUNITY=public to match the lab (see docs/05)
$ scripts/port-audit.sh creds.env 127.0.0.1:11161
$ scripts/port-audit.py  creds.env 127.0.0.1:11161
```

Both print a tab-separated table to stdout and nothing else there. MIB-support
probe results (below) go to stderr, so stdout stays a clean table a reader can pipe
into `column -t`, `awk`, or a spreadsheet. `tests/test_port_audit.sh` runs both
against [the offline lab](08-the-offline-lab.md) and diffs their output. The two
must agree byte for byte, which is why one slice owns both files rather than two
slices owning one each. All output below is [SIMULATED - snmpsim fixture, not a
hardware capture], from that same lab.

## Why this document exists

Three of the objects a port audit needs are not what a first pass at the MIBs makes
them look like. Getting any one of them wrong produces a script that runs cleanly,
prints a table, and attributes every row to the wrong port. [`docs/03`](03-reading-oids-and-tables.md)
teaches the general mechanics of index decoding; this lesson is the worked case
where getting it wrong is the default outcome, not an edge case.

### 1. Bridge port is not ifIndex

`dot1dTpFdbPort` (BRIDGE-MIB) tells you which port learned a MAC address, but the
value it returns is a `dot1dBasePort`, the bridge's own internal port numbering, not
an `ifIndex`. The two are commonly equal by coincidence on a simple switch, which is
exactly what makes this bug hide until it doesn't. A script written and tested
against a device where the numbers happen to match ships, then reads the wrong port
the first time it runs against a device where they don't. This repository's own lab
fixture makes the two numbers differ on purpose (bridge port = 100 + ifIndex), so a
script that assumes they're equal fails here instead of working by coincidence:

```
$ snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.2.1.17.1.4.1.2
BRIDGE-MIB::dot1dBasePortIfIndex.101 = INTEGER: 1
BRIDGE-MIB::dot1dBasePortIfIndex.102 = INTEGER: 2
...
```

`dot1dBasePortIfIndex`, indexed by `dot1dBasePort`, is the translation table. Walk
it once, keep the map, and translate every bridge-port-indexed value through it
before joining it to anything from `ifTable`.

### 2. LLDP's local port number has no defined relationship to ifIndex

`LLDP-MIB`'s own `LldpPortNumber` textual convention says so directly, quoted from
Cisco's shipped copy of the MIB: "A port number has no mandatory relationship to an
InterfaceIndex object." The same DESCRIPTION goes on to say that on an 802.1Q
bridge, which a Catalyst 9300 is, that number equals `dot1dBasePort`. That means it
needs exactly the translation problem 1 already solved, applied a second time to a
different source table (`lldpRemTable` / `lldpLocPortTable` instead of
`dot1dTpFdbAddress`).

There's a second wrinkle here, covered fully below under "Objects this audit never
fetches": `lldpLocPortNum` and `lldpRemLocalPortNum` are declared `not-accessible`
in their own MIB, so a real switch never answers a `GET` for them at all. Their
value exists only in the instance OID of the table that uses them as an index.

### 3. PoE's (group, port) pair is not ifIndex, and the mapping between them is undocumented

`POWER-ETHERNET-MIB`'s `pethPsePortTable` and `CISCO-POWER-ETHERNET-EXT-MIB`'s
`cpeExtPsePortTable` (which `AUGMENTS` it, so it shares the same index) are indexed
by `(pethPsePortGroupIndex, pethPsePortIndex)`, a PSE group and a port within it.
Neither MIB documents how that pair corresponds to a physical port. Decision 12 in
this effort's own decision log records that the conventional
group-equals-stack-member, port-equals-sequence-number correspondence is empirical,
not specified, and this repository does not rely on it even where it happens to
hold. Instead: `cpeExtPsePortEntPhyIndex` gives the port's `entPhysicalIndex`
(`ENTITY-MIB`), and `entAliasMappingIdentifier`, walked at
`entAliasMappingIdentifier.<entPhysicalIndex>.0`, returns a `RowPointer` whose value
is a full OID: `ifIndex.<N>`, i.e. `ifTable`'s own `ifIndex` column at instance `N`.
The trailing arc of that value is the real `ifIndex`. That's the whole chain,
`(group, port) -> entPhysicalIndex -> ifIndex`, three walks and two joins, none of
them assumed.

## Objects this audit never fetches

Four objects this audit's underlying MIBs define are declared `not-accessible` in
their own module: `vlanTrunkPortIfIndex`, `cdpCacheIfIndex`, `cdpCacheDeviceIndex`,
and `lldpLocPortNum`. Each one's value exists solely as part of the instance OID of
the table it indexes. A real Catalyst 9300 answers nothing for a `GET` against any
of them, ever, on any release. [`docs/08`](08-the-offline-lab.md) explains why this
matters as a lab-fidelity issue: the fixture used to serve all four anyway, which
meant a script that fetched them as columns passed against this repository's own
lab and would still have come back empty against real hardware, the exact failure
mode the lab exists to make impossible. Both scripts here decode every one of these
from the instance suffix `_pa_walk`/`_suffix` already has in hand, and never name
one of the four numeric OIDs at all:

| Object | Where its value actually lives |
|---|---|
| `vlanTrunkPortIfIndex` | The instance suffix of `vlanTrunkPortNativeVlan`/`vlanTrunkPortDynamicStatus`, which is the `ifIndex` directly. `CISCO-VTP-MIB`'s trunk table is, unlike the bridge/LLDP tables above, indexed directly by `ifIndex`, so no further translation is needed once decoded. |
| `cdpCacheIfIndex` | The first component of `cdpCacheTable`'s own instance OID (`cdpCacheIfIndex.cdpCacheDeviceIndex`), which is also the `ifIndex` directly. CDP's cache table is defined that way, unlike LLDP's. |
| `cdpCacheDeviceIndex` | The second component of that same instance OID. This audit never needs its value beyond using it to distinguish rows, and never fetches it as a column. |
| `lldpLocPortNum` | The middle component of `lldpRemTable`'s instance OID (`lldpRemTimeMark.lldpRemLocalPortNum.lldpRemIndex`), the bridge port number problem 2 above translates through `dot1dBasePortIfIndex`. |

`tests/test_port_audit.sh` checks this mechanically. It greps both scripts for the
four objects' numeric OIDs, not their names: both scripts' own comments name the
objects in prose to explain exactly this, which a name-based check would wrongly
flag. The test fails if either script's source contains one of the four OIDs.

## The columns

One row per switchport: every interface whose `ifType` is `ethernetCsmacd(6)` or
`ieee8023adLag(161)`. An SVI such as `Vlan1` (`ifType` `l3ipvlan(136)`) is not a
switchport and is left out.

| Column | Source | Notes |
|---|---|---|
| `ifIndex` | `ifIndex` | This run's index; see "What doesn't survive a reboot," below. |
| `ifName` | `ifName` | Short CLI-style form, `Gi1/0/1`. |
| `ifAlias` | `ifAlias` | The operator-set `description`; `-` if none is set. |
| `adminStatus` / `operStatus` | `ifAdminStatus` / `ifOperStatus` | Decoded via `reference/enums.csv`, not hardcoded in either script. |
| `speedMbps` | `ifHighSpeed` | In Mbps; doesn't saturate the way `ifSpeed` does at gigabit and above. |
| `duplex` | `dot3StatsDuplexStatus` (EtherLike-MIB) | `-` for a port this table has no row for, such as the port-channel. |
| `vlanRole` / `vlanId` | `vmVlan` (access) or `vlanTrunkPortNativeVlan` + `vlanTrunkPortDynamicStatus` (trunk) | `access`/`trunk`, or `-`/`-` if neither table has a row for this port. |
| `neighbor` / `neighborPort` | LLDP (`lldpRemSysName` / `lldpRemPortId`) preferred, CDP (`cdpCacheDeviceId` / `cdpCacheDevicePort`) as fallback | `-`/`-` if neither protocol heard anything on this port. |
| `neighborSource` | Which protocol actually answered: `lldp` or `cdp` | See "Why `neighborSource` exists," below. |
| `poeStatus` / `poeDrawMw` | `pethPsePortDetectionStatus` / `cpeExtPsePortPwrConsumption` | `-`/`-` for a port with no PoE at all (an uplink, the port-channel). That's not the same as `disabled`/`0`, which means PoE-capable but administratively off. |
| `macCount` | Count of `dot1dTpFdbPort` entries translating to this port | See mapping 1, above. This is the column that makes that mapping visible in the table rather than only internal to the script. |
| `inErrors` / `outErrors` | `ifInErrors` / `ifOutErrors` | Raw `Counter32` values for this run; see "What doesn't survive a reboot" on comparing these across runs. |

A field with no value is a single `-`, never blank, so a reader (or a script
parsing this output) can always tell "no data for this port" from "the data was an
empty string."

### Why `neighborSource` exists

LLDP and CDP can, and on this fixture's shared uplinks do, name the same neighbour.
`Te1/1/1` hears `core-sw1.example.invalid` over both protocols, because that's what
a real dual-protocol neighbour does. That's good for a reader, and it's also exactly
the thing that can hide a broken mapping 2 from a test that only looks at the
`neighbor` column. If the LLDP-side translation silently returns the wrong ifIndex,
the CDP fallback (which needs no bridge-port translation at all, since CDP's cache
table is indexed directly by `ifIndex`) still produces the right answer in that
column, and nothing downstream would show it was wrong for the wrong reason.
`neighborSource` closes that gap, for the reader and for the test suite alike. It's
how `tests/test_port_audit.sh` proves mapping 2 specifically, rather than
mapping-2-or-a-fallback-that-happens-to-agree, and it's genuinely useful to an
operator too: LLDP and CDP disagreeing is itself a signal worth seeing on
mixed-vendor gear.

## Probe, never assume

Before walking anything, both scripts probe every optional MIB this audit depends
on and print the result to stderr:

```
$ scripts/port-audit.sh creds.env 127.0.0.1:11161 >/dev/null
BRIDGE-MIB: supported
EtherLike-MIB: supported
Q-BRIDGE-MIB: unsupported
CISCO-VLAN-MEMBERSHIP-MIB: supported
CISCO-VTP-MIB: supported
CISCO-CDP-MIB: supported
LLDP-MIB: supported
POWER-ETHERNET-MIB: supported
CISCO-POWER-ETHERNET-EXT-MIB: supported
```
[SIMULATED]

`Q-BRIDGE-MIB` is probed even though neither script reads it. This lab's fixture
deliberately omits it, matching `reference/mib-support-notes.md`'s finding that no
published support list is authoritative for what a given Catalyst 9300 actually
answers (decision 16). Reporting it unsupported here, rather than silently skipping
the probe, applies the same principle to this audit specifically: every optional
MIB gets probed, not assumed, whether or not this particular script happens to need
it. If a MIB this audit does need comes back unsupported, the columns it feeds show
`-` for every row instead of the script crashing or printing invented data. The
bash implementation uses `lib/snmp_common.sh`'s own `snmp_probe_mib`. The Python
implementation uses a small walk-based counterpart (`probe_table` in
`scripts/port-audit.py`) built the same way, because
`lib/snmpaudit/mib_support.probe` needs one known instance, and none of these
tables' instances are known ahead of time.

## What doesn't survive a reboot

Neither `ifIndex` nor `entPhysicalIndex` is guaranteed stable across a reboot or an
OIR (online insertion/removal) event. Both this repository's decision log and
`reference/oids.csv`'s own notes on `ifIndex` and `entPhysicalSerialNum` say so.
This audit's output is a snapshot keyed by whatever `ifIndex` values this run's
agent handed out. If you're comparing two runs, before and after a change say, join
on the switch's serial number (`entPhysicalSerialNum` on the chassis-class entity;
see [`docs/11-inventory-audit.md`](11-inventory-audit.md)) and each port's `ifName`
or `ifAlias`, not on `ifIndex` itself. `ifIndex` persistence
(`snmp ifmib ifindex persist`) can narrow this in practice, but whether this
platform's 17.x guide actually confirms that syntax is unverified (see
[`docs/04`](04-configuring-the-switch.md)), so this audit does not rely on it.

## Both implementations, byte for byte

`tests/test_port_audit.sh` runs both scripts against the lab and diffs their
output. Getting there needed one further pin beyond what
[`docs/05`](05-walking-with-net-snmp.md) and [`docs/06`](06-walking-with-python.md)
already establish (decision 58). net-snmp's own `-Oqnet` output quotes some values
(a `SnmpAdminString` such as `lldpRemSysName`) and leaves others unquoted (a plain
`DisplayString` such as `ifDescr`), inconsistently by SMI type rather than by
whether the value is printable text. `scripts/port-audit.sh`'s `_pa_walk` strips
those quotes explicitly, rather than relying on `snmpbulkwalk`'s own formatting to
already match `scripts/port-audit.py`'s output, which goes through
`lib/snmpaudit`'s `SubprocessBackend` and its own, separately pinned normalisation.
Neither script prints a binary `OctetString` column (no raw MAC address, no VLAN
bitmap), so unlike the Python toolkit's general-purpose `render_octets`, the bash
script needs no hex-fallback path for anything this audit actually reads.

## Backends

`scripts/port-audit.py` defaults to `--backend subprocess` (`lib/snmpaudit`'s
`SubprocessBackend`), which needs only net-snmp's own command-line tools already on
`PATH`, no package installation, matching `scripts/port-audit.sh`'s own
dependencies exactly. `--backend pysnmp` selects `PysnmpBackend` instead, for a
reader who has installed `requirements.txt`. The two backends are proved to agree
in `tests/test_lib_python.py`, and this audit's own logic sits above the backend
boundary, using nothing but the `Row` structures that same test proves both
backends return identically, so the choice of backend does not change this audit's
own output.
