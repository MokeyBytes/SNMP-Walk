# Cookbook: system and hardware

Six recipes, each answering one operational question about the system itself or its
hardware with a single line, against the [offline lab](../../docs/08-the-offline-lab.md) or
a real switch. Each exists as both a shell script and a Python script; a shared helper file
per language (`_recipe_lib.sh`, `_recipe_lib.py`) holds what these recipes share: connection
and argument handling every recipe uses, plus lookup and arithmetic helpers some recipes call
once and others call more than once, kept there so bash and Python agree exactly on the same
input rather than to save typing. Neither shared file is itself a recipe.

Every recipe takes the same two arguments:

```
RECIPE AGENT CREDENTIALS_FILE
```

- `AGENT`: `host:port` of the SNMP agent, e.g. `127.0.0.1:11161` for the offline lab, or a
  real switch's `address:161`.
- `CREDENTIALS_FILE`: a credentials file in the format
  [`lib/snmp_common.sh`](../../lib/snmp_common.sh) and
  [`lib/snmpaudit`](../../lib/snmpaudit/) both read (see
  [`lib/snmp_credentials.example`](../../lib/snmp_credentials.example)). Never a community
  string or passphrase on the command line.

The Python scripts also take an optional `--backend {subprocess,pysnmp}`, defaulting to
`subprocess`: it needs only net-snmp's own command-line tools, no `pip install` (decision
50). Pass `--backend pysnmp` after installing `requirements.txt` to use the pysnmp toolkit
instead; see [`docs/06`](../../docs/06-walking-with-python.md).

Against the lab:

```
LAB_PORT=32204 lab/lab.sh up
printf 'SNMP_VERSION=2c\nSNMP_COMMUNITY=public\n' > /tmp/lab-creds.env
chmod 600 /tmp/lab-creds.env
use-cases/system/01-system-identity.sh 127.0.0.1:32204 /tmp/lab-creds.env
python3 use-cases/system/01-system-identity.py 127.0.0.1:32204 /tmp/lab-creds.env
lab/lab.sh down
```

## The six recipes

1. **[`01-system-identity`](01-system-identity.sh)**: what this device says it is:
   `sysDescr`, `sysName`, `sysContact`, `sysLocation`, `sysServices`, and `sysObjectID`
   decoded to a Catalyst 9300 product identity through `reference/oids.csv`'s own
   `CISCO-PRODUCTS-MIB` rows. A `sysObjectID` value that table doesn't cite is reported as
   unrecognised, never guessed at.
2. **[`02-uptime-reboot`](02-uptime-reboot.sh)**: `sysUpTime`, converted from TimeTicks to
   a human duration, with the reboot-detection caveat spelled out: a single poll cannot tell
   you whether the device rebooted, and even a lower reading than an earlier poll is
   genuinely ambiguous with the ~497-day wrap [`docs/03`](../../docs/03-reading-oids-and-tables.md)
   derives in full.
3. **[`03-cpu-memory`](03-cpu-memory.sh)**: CPU load from `CISCO-PROCESS-MIB`, and
   per-stack-member memory from `CISCO-ENHANCED-MEMPOOL-MIB`. Probes the older
   `CISCO-MEMORY-POOL-MIB` first and reports it plainly when the agent doesn't implement it
   (decision 16: probe, never assume; this lab's fixture omits it on purpose).
4. **[`04-environmentals`](04-environmentals.sh)**: power supplies and fans, found from
   `ENTITY-MIB`'s own `entPhysicalClass` rather than an assumed index, with power state from
   `CISCO-ENTITY-FRU-CONTROL-MIB`'s `cefcFRUPowerOperStatus`. Fan state is supposed to come
   from the same MIB's `cefcFanTrayOperStatus`; on this lab it is genuinely unsupported, and
   the recipe reports that plainly rather than inventing a status. Also probes the legacy
   `CISCO-ENVMON-MIB` path, unsupported here too.
5. **[`05-optics`](05-optics.sh)**: transceiver DOM readings (power, voltage, bias
   current, temperature), found by walking the containment tree so only sensors that belong
   to a transceiver module are shown, and computed through the
   `entSensorValue`/`Scale`/`Precision` arithmetic rather than printed raw. **Never prints a
   dBm figure**: decision 27 is open because this platform's currently shipped sensor MIB
   has no decibel-milliwatt type at all: its `entSensorType` enumeration ends at
   `specialEnum(13)` and the string doesn't appear in the module. Power is shown in watts and
   the derived milliwatts; converting further to dBm is the reader's own arithmetic on a
   linear value.
6. **[`06-config-saved`](06-config-saved.sh)**: has the running configuration been saved?
   Compares `CISCO-CONFIG-MAN-MIB`'s `ccmHistoryRunningLastChanged` against
   `ccmHistoryRunningLastSaved`; `LastChanged > LastSaved` means unsaved changes exist. Like
   every TimeTicks comparison, this is ambiguous with the same ~497-day wrap recipe 2 caveats;
   see [`docs/03`](../../docs/03-reading-oids-and-tables.md) and the recipe's own output.

## Why some readings come back "unsupported"

Recipes 3 and 4 probe MIBs this repository's offline lab deliberately omits
(`CISCO-ENVMON-MIB`, `CISCO-MEMORY-POOL-MIB`, and `CISCO-ENTITY-FRU-CONTROL-MIB`'s
`cefcFanTrayOperStatus` column specifically), so a reader sees the actual shape of "probe,
never assume" (decision 16) rather than a script that only works against a fixture built to
make every branch succeed. Against a real Catalyst 9300 the exact same probes may answer
differently; the point of this repository's lab is that the script's *behaviour* (report
unsupported, never blank, never invented) doesn't depend on which way it goes.

## Every value shown is simulated

Every recipe's own output ends with a line saying so (decision 4). No physical switch was
available while building this repository; the offline lab is a `snmpsim` fixture seeded from
`reference/oids.csv`, never a capture from real hardware.
