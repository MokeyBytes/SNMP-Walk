# Inventory audit

`scripts/inventory-audit.sh` and `scripts/inventory-audit.py` reconstruct a switch's
physical inventory in one command: the containment tree, stack membership and role, and
model, serial and revision for every chassis, module, power supply, fan, port and
transceiver. Run against the offline lab:

```
$ lab/lab.sh up
$ cp lib/snmp_credentials.example /tmp/creds.env    # fill in real credentials against a switch
$ echo -e "SNMP_VERSION=2c\nSNMP_COMMUNITY=public" > /tmp/creds.env && chmod 600 /tmp/creds.env
$ scripts/inventory-audit.sh /tmp/creds.env 127.0.0.1 11161
```

**Simulated.** Every value below came from the offline lab (`docs/08-the-offline-lab.md`),
not a real Catalyst 9300. `scripts/inventory-audit.py /tmp/creds.env 127.0.0.1 11161`
produces the identical report. `tests/test_inventory_audit.sh` diffs each script's output
against a checked-in expected report, `tests/inventory-audit.expected`, and diffs the two
scripts against each other as a second, independent check.

```
Inventory audit (simulated lab data; see docs/08-the-offline-lab.md)
Agent: 127.0.0.1:11161

Physical containment tree (entPhysicalContainedIn), each entity's class, model, serial and revision:

1 stack "Stack" model=- serial=- hw-rev=-
  1000 chassis "Switch 1" model=C9300-48P serial=FCW2140L0GH hw-rev=- role=active stack#=1 priority=15 state=ready mac=00:1a:6d:aa:bb:00
    1001 module "Switch 1 Fixed Module 1" model=C9300-48P serial=- hw-rev=A0 module-status=ok
      1101 port "Gi1/0/1" model=- serial=- hw-rev=- ifIndex=1
      ...
      1109 port "Te1/1/1" model=- serial=- hw-rev=- ifIndex=17
        11091 module "Te1/1/1 SFP+ Module" model=SFP-10G-SR serial=AVA21400101 hw-rev=-
          110911 sensor "Te1/1/1 rx power" model=- serial=- hw-rev=- reading=0.40mW type=watts status=ok
          110912 sensor "Te1/1/1 tx power" model=- serial=- hw-rev=- reading=0.63mW type=watts status=ok
          110913 sensor "Te1/1/1 voltage" model=- serial=- hw-rev=- reading=3.30V type=voltsDC status=ok
          110914 sensor "Te1/1/1 bias current" model=- serial=- hw-rev=- reading=0.03000A type=amperes status=ok
          110915 sensor "Te1/1/1 temperature" model=- serial=- hw-rev=- reading=34.5C type=celsius status=ok
      1110 port "Te1/1/2" model=- serial=- hw-rev=- ifIndex=18
    1005 container "Switch 1 Power Supply Bay A" model=- serial=- hw-rev=-
      1010 powerSupply "Switch 1 Power Supply A" model=PWR-C1-715WAC serial=LIT21400001 hw-rev=- power=on
    1006 container "Switch 1 Fan Bay" model=- serial=- hw-rev=-
      1020 fan "Switch 1 Fan Tray" model=C9300-FAN-T2 serial=- hw-rev=- fan-status=unsupported
    10001 sensor "Switch 1 Chassis Temp Sensor" model=- serial=- hw-rev=- reading=42C type=celsius status=ok
  2000 chassis "Switch 2" model=C9300-48P serial=FCW2140L0GJ hw-rev=- role=standby stack#=2 priority=14 state=ready mac=00:1a:6d:aa:cc:00
    ...
```

Every numeric OID this script prints is a row in `reference/oids.csv`; this document cites
each one by name rather than repeating its arcs.

## The containment tree is reconstructed, not assumed

`entPhysicalContainedIn` gives each entity's immediate parent (`entPhysicalIndex`, or `0`
at the root). Nothing about a switch's inventory is flat and nothing about its depth is
fixed: a stack contains chassis, a chassis contains modules and containers, a container
holds a power supply or a fan, a module holds ports, and a port can itself contain a
transceiver module carrying sensor entities. Both scripts walk the whole table once,
build a `(child, parent)` map, and print it depth-first from whichever entity has
`entPhysicalContainedIn = 0`. The lab's fixture is single-rooted, one `stack(11)` entity
containing both chassis, five levels deep at its deepest point (`stack` -> `chassis` ->
`module` -> `port` -> `module` -> `sensor`). Neither script hardcodes that depth;
`tests/test_inventory_audit.sh` asserts specific nesting levels for entities at each
depth, so flattening the tree or assuming a fixed depth goes red.

A report renders only what it can reach from that root: an entity whose own
`entPhysicalContainedIn` names a parent that itself never renders (a broken chain, not
just a missing root) would otherwise disappear with no warning and a successful exit.
Both scripts compare the entities the agent returned against the entities actually
rendered and name any gap on stderr. `tests/test_inventory_audit.sh` proves this against
a second lab instance, seeded from a copy of the tracked fixture with one entity's
`entPhysicalContainedIn` repointed at an index that does not exist.

`entPhysicalIndex` itself never appears as a fetched column: RFC 4133 declares it
`not-accessible`, since it exists only as the trailing arc of every other column's own
instance OID. Both scripts decode it from there, the same principle the port audit
applies to `vlanTrunkPortIfIndex`, `cdpCacheIfIndex`, `cdpCacheDeviceIndex` and
`lldpLocPortNum` (`docs/10-port-audit.md`).

## Stack membership: CISCO-STACKWISE-MIB, not CISCO-STACK-MIB

Cisco's own MIB support list for this platform includes `CISCO-STACKWISE-MIB` and omits
the older `CISCO-STACK-MIB`, which is CatOS-era and predates StackWise entirely
(`reference/mib-support-notes.md`). This script reads stack membership from
`cswSwitchInfoTable`, indexed by `entPhysicalIndex`: `cswSwitchNumCurrent`,
`cswSwitchRole`, `cswSwitchSwPriority`, `cswSwitchState` and `cswSwitchMacAddress`,
joined onto whichever tree entity shares that index (this fixture's chassis rows; the
join is on the index alone, not on assuming a class, since decision 16's own caution
against assuming MIB behaviour extends to assuming which `entPhysicalClass` a stack
member reports as).

`cswSwitchRole`'s enum text (`reference/enums.csv`) is `master(1)`/`member(2)`/`notMember(3)`/`standby(4)`,
wording from CatOS-era StackWise, not the `active`/`standby`/`member` vocabulary modern
IOS-XE's own CLI uses. Both scripts read that raw label from `reference/enums.csv` at
runtime and map `master` to `active` in their display layer, leaving the rest as read;
`tests/test_inventory_audit.sh` asserts both the mapped output and that the raw word
`master` never leaks into the report.

## The sensor arithmetic

`CISCO-ENTITY-SENSOR-MIB` (not the IETF standard `ENTITY-SENSOR-MIB`; Cisco's own support
list for this platform lists the former and not the latter) reports a reading as three
separate integers that must be combined:

```
actual_value = entSensorValue x 10^(scale exponent) x 10^(-precision)
```

`entSensorScale` is an enum from `yocto(1)` (10⁻²⁴) to `yotta(17)` (10²⁴); `entSensorPrecision`
is the number of implied decimal places. Cisco's enum text is not sorted by magnitude:
`exa(14)` precedes `peta(15)` in the MIB despite 10¹⁸ > 10¹⁵. Neither script hardcodes a
lookup table shaped like that ordering; each reads the value-to-label mapping from
`reference/enums.csv` at runtime and keys its own exponent table by the SI meaning of the
*label* rather than the value's position.

Worked from this lab's own fixture, `Te1/1/1`'s five DOM sensors:

| Sensor | entSensorType | entSensorScale | entSensorPrecision | entSensorValue | Computed |
|---|---|---|---|---|---|
| rx power | `watts(6)` | `milli(8)` = 10⁻³ | 2 | 40 | 40 x 10⁻³ x 10⁻² = 0.0004 W → **0.40 mW** |
| tx power | `watts(6)` | `milli(8)` = 10⁻³ | 2 | 63 | 63 x 10⁻³ x 10⁻² = 0.00063 W → **0.63 mW** |
| voltage | `voltsDC(4)` | `units(9)` = 10⁰ | 2 | 330 | 330 x 10⁰ x 10⁻² = **3.30 V** |
| bias current | `amperes(5)` | `milli(8)` = 10⁻³ | 2 | 3000 | 3000 x 10⁻³ x 10⁻² = **0.03000 A** (30 mA) |
| temperature | `celsius(8)` | `units(9)` = 10⁰ | 1 | 345 | 345 x 10⁰ x 10⁻¹ = **34.5 C** |

The chassis temperature sensors show why `entSensorPrecision` can be zero: `entPhysicalIndex`
`10001`'s raw reading is `value=42, scale=units(9), precision=0`, which is exactly `42`, no
decimal point at all. A script that always prints one decimal place would print `42.0`,
a digit the agent never sent.

Both scripts compute this with exact integer/string digit-shifting, never floating point.
`entSensorValue` and the derived exponent are combined by moving the decimal point the
right number of places through string slicing, not by multiplying floats and rounding. The
two implementations, written independently, produce byte-identical digits for exactly this
reason. `tests/test_inventory_audit.sh` checks the result a third way: real floating-point
arithmetic in `awk`, from the raw values it walks itself, live, from the lab, a different
method arriving at the same numbers, anchored to each sensor's own line in the report so
two same-unit sensors trading readings cannot pass by both appearing somewhere in the file.

**`watts(6)` readings are shown in milliwatts**, not raw watts. The formula above already
produces a number in the base SI unit (`0.0004` W). This script multiplies that by 1000
for display, since a fraction of a watt is not how anyone reads an optical power budget.

### Why there is no dBm figure anywhere in this report

Decision 27 in this effort's own record was left open rather than guessed at, and this
script resolves it by not guessing: **this platform's `CISCO-ENTITY-SENSOR-MIB` defines no
decibel-milliwatt sensor type.** Its `entSensorType` enumeration (`reference/enums.csv`)
runs `other(1)` through `specialEnum(13)` and stops; the string "dBm" appears nowhere in
the module. A research pass that fed an earlier draft of this effort's own scout return
claimed a `dBm(14)` value was added in a 2003 revision. That claim does not hold up
against the module text itself, and this script does not act on it.

**Unverified against real hardware.** What this lab's own fixture reports for optical
power is `watts(6)`, scaled to milliwatts as shown above; no C9300 has been walked to
confirm a real switch answers the same way, and decision 27 remains open on that point.
Converting a milliwatt reading to dBm is one line of arithmetic (`10 x log10(mW)`;
`0.40 mW -> -3.98 dBm`), and it is the reader's own arithmetic to do, on a value this
script actually received, rather than a unit this script invents on the switch's behalf.
`tests/test_inventory_audit.sh` asserts no `reading=...dBm` figure is ever printed.

## Probe, never assume: `CISCO-ENTITY-FRU-CONTROL-MIB`

This report reads power-supply and module operational status
(`cefcFRUPowerOperStatus`, `cefcModuleOperStatus`) from `CISCO-ENTITY-FRU-CONTROL-MIB`,
and both are populated on this lab's fixture (`power=on`, `module-status=ok`, above). The
same MIB also defines a fan-tray table, `cefcFanTrayOperStatus`, and this agent, despite
supporting the rest of the MIB, does not populate it. This report probes it directly with
a targeted `GET` per fan entity, the same "ask the agent, don't trust a support list"
principle `mib_support.probe` and `snmp_probe_mib` apply elsewhere in this repository
(decision 16), and prints `fan-status=unsupported` rather than a blank field or an invented
status. `tests/test_inventory_audit.sh` checks both halves of this pair: the populated
power-supply rows and the genuinely-absent fan rows, so a change that started printing a
blank or a guessed value in either direction goes red.

## `entAliasMappingIdentifier`: physical entity to `ifIndex`

Each port entity's row in the tree carries `ifIndex=N`, resolved through
`entAliasMappingTable`. Its `entAliasMappingIdentifier` column is a `RowPointer`, an OID
rather than a plain integer, pointing at a conceptual row elsewhere in the MIB tree. For
this repository's purposes, that row is always `ifIndex.N`, and the ifIndex is the
*trailing arc* of the pointer's own value, not something fetched separately. Walking
`entAliasMappingIdentifier` once and reading the last arc of each returned OID is the whole
mechanism; `entAliasLogicalIndexOrZero`, part of the table's index, is never fetched as a
column, for the same not-accessible reason `entPhysicalIndex` isn't.

## What's stable across a reboot, and what isn't

Neither `entPhysicalIndex` nor `ifIndex` is guaranteed stable across a reboot or an
online-insertion-and-removal (OIR) event; Cisco says so directly for both. Comparing two
runs of this audit by index alone, days apart, risks comparing two different physical
entities that happen to share a number. `entPhysicalSerialNum` is the stable key: a power
supply keeps its serial number for its whole service life regardless of which bay it's
plugged into or how the agent happens to have numbered it this boot.

## Unsupported MIBs, deliberately

This lab deliberately does not implement `CISCO-ENVMON-MIB`, `CISCO-FLASH-MIB` or
`CISCO-MEMORY-POOL-MIB` (`docs/08-the-offline-lab.md`); this script doesn't probe them,
since none of the three are within a physical inventory's scope (they belong to the
system/hardware cookbook, `use-cases/system/`). The fan-tray probe above is this script's
own, in-scope instance of the same "probe, never assume" discipline: a real branch this
agent does not answer, reported as `unsupported`.

## Two implementations, two ways to reach the agent

`scripts/inventory-audit.py` defaults to `lib.snmpaudit.backends.pysnmp_backend.PysnmpBackend`.
Pass `--backend subprocess` to use `SubprocessBackend` instead, which shells out to
net-snmp's own command-line tools rather than a Python SNMP library, on a host where
installing packages is not an option (decision 6). Both backends, and
`scripts/inventory-audit.sh`'s own direct use of those same command-line tools, produce
byte-identical reports against this lab (`tests/test_inventory_audit.sh`), including
`hw-rev=A0` on both stack members' Fixed Module rows, a printable string that looks like a
single hex byte and must render as text, and `cswSwitchMacAddress`, the lexicographically
last populated column in this fixture's whole tree, where a naive walk risks mistaking
net-snmp's own end-of-walk marker for real data past the last row.
