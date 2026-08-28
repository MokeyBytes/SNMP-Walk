# Interfaces and layer 2

Six recipes, each answering one operational question with one walk. Each exists as a
shell script and a Python script that produce the same rows in the same order; run
whichever one your environment already has the tools for.

```
./01-interface-inventory.sh AGENT CREDENTIALS_FILE
python3 01-interface-inventory.py AGENT CREDENTIALS_FILE [--backend subprocess|pysnmp]
```

`AGENT` is `host:port`, e.g. `127.0.0.1:11161` against [the offline lab](../../docs/08-the-offline-lab.md).
`CREDENTIALS_FILE` is the same `KEY=VALUE` file [`docs/05`](../../docs/05-walking-with-net-snmp.md)
and [`docs/06`](../../docs/06-walking-with-python.md) describe; see
[`lib/snmp_credentials.example`](../../lib/snmp_credentials.example). Neither script
accepts a community string or a passphrase as an argument. That is not because it would
show up in a process listing. net-snmp overwrites its own arguments while parsing them,
so a `ps` run a moment later shows nothing there. The real exposure is shell history, plus
whatever execve auditing or `set -x` records at the instant the process starts. `docs/05`
works through both in full. The Python scripts default to `SubprocessBackend`, which needs
only net-snmp's own command-line tools, already required for the shell scripts; pass
`--backend pysnmp` to use the pysnmp-based backend instead, once
[`requirements.txt`](../../requirements.txt) is installed.

Output is one header line plus one tab-separated row per result, meant to be piped into
`column -t -s $'\t'` for reading or `cut -f2` for scripting. All output below came from a
real run against [the offline lab](../../docs/08-the-offline-lab.md) with `column -t`
applied for legibility, and is **[SIMULATED]** throughout: invented fixture data, never a
capture from real hardware.

## The four objects that never answer (decision 47)

Four objects touched by these recipes are declared `not-accessible` in their own MIB
module: `vlanTrunkPortIfIndex`, `cdpCacheIfIndex`, `cdpCacheDeviceIndex`, and
`lldpLocPortNum`. A real switch never returns any of them as a value, because each one's
value already sits inside the instance OID of every other column in its row. Recipes 4,
5 and 6 all decode one of these straight from the OID rather than fetching it, and none
of the three does it the same way:

- **04** (`vlanTrunkPortIfIndex`): the whole instance suffix, since the table has a
  single-component index and it turns out to equal `ifIndex` directly on this platform
  (confirmed against the fixture, not assumed).
- **05**: a different case, not the same pattern as the four above. RFC 4188 declares
  `dot1dTpFdbAddress` read-only, so a switch can answer a `GET` on it. This table indexes
  itself by that object, so the answer would only repeat the six decimal octets already
  sitting in the instance suffix. Recipe 05 decodes those octets directly rather than
  spending a redundant `GET` on them, the same worked example
  [`docs/03`](../../docs/03-reading-oids-and-tables.md) does by hand.
- **06** (`cdpCacheIfIndex`, `cdpCacheDeviceIndex`): the first of the suffix's two
  components, since `cdpCacheIfIndex` is `ifIndex` directly.
- **06** (`lldpLocPortNum`, via the *remote* table's `lldpRemLocalPortNum`): the middle of
  the suffix's three components, translated through `dot1dBasePortIfIndex`. This one is
  **not** `ifIndex` directly. LLDP-MIB's own `LldpPortNumber` textual convention says so
  outright: "a port number has no mandatory relationship to an InterfaceIndex object", and
  on an 802.1D/802.1Q bridge it equals `dot1dBasePort` instead.

That last point is worth being explicit about, because it is easy to assume CDP and LLDP
decode the same way and they don't. `cdpCacheIfIndex` is `ifIndex`. LLDP's local port
number is a bridge port number and needs the same translation table BRIDGE-MIB itself
uses.

## The per-VLAN MAC table technique: unverified (decision 15)

An SNMPv2c community suffixed `@VLAN` (`public@25`), or an SNMPv3 context named
`vlan-VLAN`, is a widely described way to scope a BRIDGE-MIB read to a single VLAN on
Cisco IOS/IOS-XE switches. **Recipe 05 does not use either.** The command syntax itself is
confirmed generic, but nothing found for this repository names a primary Cisco source
confirming it for the Catalyst 9300 specifically. The closest thing on record is unlinked
community discussion, not documentation. The offline lab also has no per-VLAN separation
to demonstrate the technique against even if it were confirmed. One community, one
fixture, no VLAN-scoped view to walk.

Two things would settle it. A primary Cisco source naming the Catalyst 9300 explicitly.
Or running the technique against real hardware, which needs no new code for its v3 half.
[`lib/snmp_credentials.example`](../../lib/snmp_credentials.example) already carries
`SNMP_CONTEXT=`, and the subprocess backend already passes it through as `-n`. Set
`SNMP_CONTEXT=vlan-25` in a credentials file, rerun recipe 05 against real hardware, and
compare the result against the same switch's global table. That closes decision 15 in one
step, for whoever has the hardware to run it.

Recipe 05 uses the technique that is both confirmed and demonstrable instead, the global
`dot1dTpFdbTable` walk, translated through `dot1dBasePortIfIndex` the same way every other
bridge-port lookup in this directory is.

## 1. Interface inventory

*What ports exist, their names, aliases and operational state.*

`IF-MIB::ifTable` and `ifXTable` (RFC 2863), joined on `ifIndex`: `ifDescr` (the fixed
vendor/type string), `ifName` (the short CLI-style name), `ifAlias` (the operator-set
description), and both `ifAdminStatus` and `ifOperStatus`, resolved to their label.

```
$ ./01-interface-inventory.sh 127.0.0.1:11161 creds/lab.env
ifIndex  ifDescr                  ifName   ifAlias                             adminStatus/operStatus
1        GigabitEthernet1/0/1     Gi1/0/1  DATA - access                       up/up
...
8        GigabitEthernet1/0/8     Gi1/0/8  up/down
...
16       GigabitEthernet2/0/8     Gi2/0/8  shutdown - spare                    down/down
17       TenGigabitEthernet1/1/1  Te1/1/1  UPLINK to core-sw1.example.invalid  up/up
...
22       Vlan1                    Vl1      management SVI                      up/up
```
*(22 rows; middle rows elided here for length, not in the real output. Port 8's alias field
is genuinely empty, not omitted, but `column -t` treats an empty field the same as a
missing one and collapses it: `up/down` lands right after `Gi1/0/8` instead of under
`adminStatus/operStatus`. This is real `column -t` output, not a formatting mistake in
this document. Piping to `cut -f4` instead shows the empty field for what it is.)*

## 2. Error counters

*Which ports are actually erroring, and on what.*

`IF-MIB`'s `ifInErrors`/`ifOutErrors`/`ifInDiscards`/`ifOutDiscards` (RFC 2863) and
`EtherLike-MIB`'s `dot3StatsFCSErrors` (RFC 3635), joined on `ifIndex`. `dot3StatsIndex`
equals the corresponding `ifIndex` on a point-to-point MAC-layer port, so this join needs
no translation table. Only ports with at least one non-zero counter print. A port audit
lists every port; this recipe answers which ones need attention. `EtherLike-MIB` is
probed first (decision 16) and reported unsupported, never blank, if the agent doesn't
implement it. The two languages probe it differently: the shell does a bounded walk of
the whole column, the Python script a `GET` of one instance. Both read this fixture the
same way because `EtherLike-MIB` here is either fully populated or fully absent, but the
two probes can disagree on hardware that only partly implements it.

```
$ ./02-error-counters.sh 127.0.0.1:11161 creds/lab.env
ifIndex  ifDescr               ifInErrors  ifOutErrors  ifInDiscards  ifOutDiscards  dot3StatsFCSErrors
3        GigabitEthernet1/0/3  47          3            12            0              41
```
*(One row: every other port in the fixture is clean. `Gi1/0/3` is deliberately seeded
with error counters and half-duplex, per `docs/08`.)*

## 3. VLAN membership

*Which access VLAN each port is in.*

`CISCO-VLAN-MEMBERSHIP-MIB::vmMembershipTable`, indexed directly by `ifIndex`. No
translation table is needed here, unlike three of this directory's other five recipes.
`vmVlan` is the access VLAN; `vmVlanType` and `vmPortStatus` are resolved to their label.
Trunk ports are absent from this table by the MIB's own design (see recipe 4). The
standards-track alternative, `Q-BRIDGE-MIB`, is probed first and reported unsupported. It
is cited in `reference/oids.csv`, but this fixture, matching
[`reference/mib-support-notes.md`](../../reference/mib-support-notes.md), does not
populate it. That is a genuinely unsupported branch, not a placeholder.

```
$ ./03-vlan-membership.sh 127.0.0.1:11161 creds/lab.env
vlan-membership: Q-BRIDGE-MIB::dot1qVlanStaticName is unsupported on this agent; CISCO-VLAN-MEMBERSHIP-MIB used instead
ifIndex  ifDescr               vmVlan  vmVlanType  vmPortStatus
1        GigabitEthernet1/0/1  10      static      active
...
16       GigabitEthernet2/0/8  10      static      shutdown
```
*(16 rows, one per access port; middle rows elided. The first line is the Q-BRIDGE-MIB
unsupported notice, printed to stderr.)*

## 4. Trunk configuration

*Which ports are trunking, their native VLAN and allowed list.*

`CISCO-VTP-MIB::vlanTrunkPortTable`. `vlanTrunkPortVlansEnabled` is a 128-octet bitmap,
one bit per VLAN, per CISCO-VTP-MIB's own description: "the first octet specifies VLANs 0
through 7 ... the most significant bit represents the lowest numbered VLAN". Decoded bit
by bit here rather than printed as an opaque blob. A fetch that doesn't return all 128
octets, whether a transport failure or a genuinely missing instance, prints the literal
marker `FETCH-FAILED` instead of a truncated or blank list, with the reason on stderr.

```
$ ./04-trunk-configuration.sh 127.0.0.1:11161 creds/lab.env
ifIndex  ifDescr                  trunkStatus  nativeVlan  nativeVlanName  vlansEnabled
17       TenGigabitEthernet1/1/1  trunking     99          MGMT-NATIVE     1,10,20,99
18       TenGigabitEthernet1/1/2  trunking     99          MGMT-NATIVE     1,10,20,99
19       TenGigabitEthernet2/1/1  trunking     99          MGMT-NATIVE     1,10,20,99
20       TenGigabitEthernet2/1/2  trunking     99          MGMT-NATIVE     1,10,20,99
21       Port-channel1            trunking     99          MGMT-NATIVE     1,10,20,99
```

## 5. MAC address table

*What is learned where, resolved to real interfaces.*

`BRIDGE-MIB::dot1dTpFdbTable` (RFC 4188). **Bridge port is not `ifIndex`.**
`dot1dTpFdbPort` returns a `dot1dBasePort`, the bridge's own internal 1..N port
numbering; every one gets translated through `dot1dBasePortIfIndex` before printing,
rather than assumed to already be `ifIndex`. The MAC address itself is never fetched as a
value. `dot1dTpFdbAddress` is indexed by itself, so the six decimal arcs already in each
row's instance suffix are the address (see "the four objects that never answer", above,
for why that GET would be redundant rather than impossible here).

```
$ ./05-mac-address-table.sh 127.0.0.1:11161 creds/lab.env
macAddress         bridgePort  ifIndex   ifDescr                  status
00:1a:6d:aa:bb:00  0           unmapped                           self
aa:bb:cc:00:00:01  101         1         GigabitEthernet1/0/1     learned
aa:bb:cc:00:00:02  105         5         GigabitEthernet1/0/5     learned
aa:bb:cc:00:00:03  109         9         GigabitEthernet2/0/1     learned
aa:bb:cc:00:00:04  117         17        TenGigabitEthernet1/1/1  learned
```
*(The switch's own MAC, status `self`, carries bridge port `0`: not a real port, so
`ifIndex` prints `unmapped` rather than a wrong guess.)*

## 6. Neighbour discovery

*What is connected, via both LLDP and CDP.*

`CISCO-CDP-MIB::cdpCacheTable` and `LLDP-MIB::lldpRemTable`, one walk each, joined back to
`ifIndex` two different ways (see "the four objects that never answer", above). Both
protocols name the same two neighbours here, and CDP needs no translation table at all, so
this is real evidence LLDP's `dot1dBasePortIfIndex` translation lands on the right
interface. It is not proof. Both paths read the one fixture this repository generated from
its own assumptions, and this fixture has only two LLDP rows, too few to distinguish a
correct table lookup from any formula that happens to fit two points (decision 68).

`LLDP-MIB::lldpLocPortDesc`, cited but unused by any recipe here, gives a third check that
is more independent still. It names the local port directly; by RFC it "equals `ifDescr`
when the agent supports RFC 2863". Querying `lldpLocPortDesc.117` and `.119` and matching the
result against `ifIndex` 17 and 19's `ifDescr` from recipe 1 confirms the same interfaces
by a route that never touches `dot1dBasePortIfIndex`, and `tests/test_use_cases_interfaces.sh`
does exactly that.

```
$ ./06-neighbor-discovery.sh 127.0.0.1:11161 creds/lab.env
protocol  ifIndex  ifDescr                  neighborId                neighborAddress    neighborPort             platform
cdp       17       TenGigabitEthernet1/1/1  core-sw1.example.invalid  0a:00:00:01        TenGigabitEthernet1/1/3  cisco WS-C9500-24Y4C
cdp       19       TenGigabitEthernet2/1/1  core-sw2.example.invalid  0a:00:00:02        TenGigabitEthernet1/1/4  cisco WS-C9500-24Y4C
lldp      17       TenGigabitEthernet1/1/1  core-sw1.example.invalid  aa:bb:cc:dd:00:01  TenGigabitEthernet1/1/3
lldp      19       TenGigabitEthernet2/1/1  core-sw2.example.invalid  aa:bb:cc:dd:00:02  TenGigabitEthernet1/1/4
```
*(`neighborAddress` prints `cdpCacheAddress`/`lldpRemChassisId` as raw octets,
colon-separated. Neither is cited in `reference/oids.csv` as a distinguished address
type, so this recipe doesn't guess at a structure the citation doesn't back.)*

## What every recipe shares

`_lib.sh` holds the rendering and walk helpers every shell recipe here sources, after
`lib/snmp_common.sh`. It turns one net-snmp `-Oqnet` line into the value this
repository's tables print (matching `lib/snmpaudit/backends.render_octets`, decision 58),
and bounds a walk to one column with a strict-descendant check against a walk running
past the end of the agent's tree (decision 59). Every recipe here sets its own exit trap
after `lib/snmp_common.sh` builds its credentials directory, so each one calls
`snmp_cleanup_credentials` from that trap explicitly rather than losing the library's own
cleanup outright (decision 66); no recipe leaves the community string on disk after it
exits. `_lib.sh` isn't a recipe itself, and every recipe still runs standalone in one
line. The Python recipes need no equivalent: they call `lib.snmpaudit` directly, which
already does all three.
