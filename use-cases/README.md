# Cookbook

Twelve recipes across two directories. A recipe answers one operational question with
one walk: "what VLAN is this port in", not "give me everything about this switch." If
you already know which question you have, this is the flat reference to reach for
instead of reading the numbered lessons in `docs/` front to back.

- [`interfaces/`](interfaces/README.md): ports, VLANs, trunks, the MAC table, neighbour
  discovery.
- [`system/`](system/README.md): system identity, uptime, CPU and memory,
  environmentals, transceiver optics, whether the running config is saved.

Each recipe exists twice, once as a shell script and once in Python, and both produce
the same output for the same input (a recipe pair). Neither depends on the other; run
whichever one your environment already has the tools for. Every recipe's shell and
Python form takes the same two positional arguments:

```
RECIPE CREDENTIALS_FILE AGENT
```

`CREDENTIALS_FILE` is the one file holding whatever secret the walk needs, in the
`KEY=VALUE` format `lib/snmp_common.sh` and `lib/snmpaudit` both read; see
[`lib/snmp_credentials.example`](../lib/snmp_credentials.example) and
[`docs/05`](../docs/05-walking-with-net-snmp.md). `AGENT` is `host:port`, e.g.
`127.0.0.1:11161` against [the offline lab](../docs/08-the-offline-lab.md), or a real
switch's `address:161`. Never a community string or a passphrase as a command-line
argument. That is not because it would show up in a process listing. net-snmp overwrites
its own arguments while parsing them, so a `ps` run a moment later shows nothing there.
The real exposure is shell history, plus whatever execve auditing (`auditd`, on the
primary target) or a script's own `set -x` trace records at the instant the process
starts. `docs/05` works through both in full. The Python scripts also take an optional
`--backend {subprocess,pysnmp}`, defaulting to `subprocess`, which needs only net-snmp's
own command-line tools and no `pip install`; see [`docs/06`](../docs/06-walking-with-python.md).

For what each individual recipe answers, the MIB it reads, and its own worked output,
see the README inside `interfaces/` or `system/` — this page is the index, not a copy of
either.
