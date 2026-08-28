# 9. Installing on RHEL

This repository's primary target is RHEL and its rebuilds (decision 17). This lesson
covers what to install before any of the others: the net-snmp command-line tools every
`.sh` example runs, and the Python interpreter the `lib/snmpaudit` toolkit and the
offline lab both need. It doesn't cover configuring the switch
([`docs/04`](04-configuring-the-switch.md)), MIB files
([`docs/07`](07-mibs-on-your-workstation.md)), or the lab itself
([`docs/08`](08-the-offline-lab.md)) beyond the one gotcha specific to installing it here.

Every command below was run against Red Hat's own container images, not just listed
(decision 23): `registry.access.redhat.com/ubi8/ubi`, `ubi9/ubi`, and `ubi10/ubi`, each
pulled and executed fresh while writing this lesson. Those images are minimal bases, so
an interpreter or tool being absent below reflects the image, not necessarily a full
server install; the packages named still apply either way.

## The net-snmp command-line tools

```
sudo dnf install -y net-snmp-utils
```

This works from the default repositories on RHEL 8, 9, and 10 alike. No EPEL, no
CodeReady Builder/CRB, nothing extra to enable. It pulls in `net-snmp-libs`, which
carries 68 MIB files under `/usr/share/snmp/mibs` (that's what `IF-MIB` and the rest of
the standard set resolve against out of the box; see `docs/07` for the full story,
including the one difference from Debian worth knowing about if you've used net-snmp
there before).

What you get differs by release, confirmed by running `snmpget -V` and `dnf install`
against each image directly:

| Release | net-snmp version |
|---|---|
| RHEL 8 | 5.8 |
| RHEL 9 | 5.9.1 |
| RHEL 10 | 5.9.4.pre2 |

All three offer the same SNMPv3 algorithm range: `snmpget --help` on each lists
`MD5\|SHA\|SHA-224\|SHA-256\|SHA-384\|SHA-512` for `-a` and `DES\|AES\|AES-192\|AES-256`
for `-x`. That's the workstation's ceiling, not the switch's: a Catalyst 9300 offers only
`MD5`/`SHA` for authentication and a vendor-specific key-localisation scheme for
`AES-192`/`AES-256` that the standard client implements differently, so the
interoperable choice against this platform is `SHA-1` with `AES-128` even though the
client here can do more. `docs/04` covers why in full.

None of the three images ships a client `/etc/snmp/snmp.conf` at all. If you've fought
the Debian/Ubuntu `mibs :` default before, you won't hit it here — there's no file for
it to be in. See `docs/07` for what that means for MIB name resolution.

## Python, for the toolkit and the offline lab

`lib/snmpaudit`'s `pysnmp` backend needs Python 3.10 or newer (decision 18). `pip` isn't
present on any of the three stock images either way. What's already there varies enough
that the same install command matters more than it might look:

| Release | Stock `python3` | Stock `pip` |
|---|---|---|
| RHEL 8 | absent | absent |
| RHEL 9 | 3.9.25 | absent |
| RHEL 10 | 3.12.14 | absent |

RHEL 10's stock interpreter already clears the 3.10 floor; the other two don't, and RHEL
8 doesn't have one at all. Rather than branch the instructions per release, install the
same two packages everywhere:

```
sudo dnf install -y python3.12 python3.12-pip
```

This resolves and installs cleanly on all three: on RHEL 10 it's effectively a
`python3-pip` install onto the interpreter that's already there, and on RHEL 8 and 9 it
lays down a parallel `python3.12` alongside whatever `python3` already means, without
touching it. Either way you get a `python3.12` binary and `python3.12 -m pip`.

Build the toolkit's virtual environment from that interpreter directly, never from
plain `python3` (RHEL 8 and 9's `python3`, where it exists at all, is still too old for
`pysnmp`):

```
python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

Confirmed clean on all three images: `pysnmp==7.1.29`, `pysmi==2.0.0`, and
`pyasn1==0.6.4` install without error, and every symbol `docs/06`'s examples import
resolves. `pysmi` is pinned and installed explicitly on purpose, not left for `pysnmp`
to pull in — it doesn't declare `pysmi` as a dependency, so a `pip install pysnmp` alone
leaves anything doing a name-based lookup (`ObjectIdentity(...)`) failing at that lookup,
not at install time (decision 31; `docs/08` documents the identical gotcha in `snmpsim`
itself, one layer down).

If installing even a parallel interpreter isn't on the table, `SubprocessBackend` is the
toolkit's other half for exactly that case: it shells out to the `net-snmp-utils`
binaries above and never imports `pysnmp`, so it runs on whatever `python3` the box
already has, RHEL 8's absent one aside.

## The offline lab's venv picks up the wrong `python3` on RHEL 8 and 9

`lab/lab.sh up` builds its own virtual environment the first time it runs, and it does
that with plain `python3`, not `python3.12`. On RHEL 10 that's a non-issue, since stock
`python3` already is 3.12. On RHEL 8 and 9, it isn't, and the lab's own dependencies —
`snmpsim`, which needs the same `pysnmp` and the same Python 3.10 floor — fail to
resolve. Run `lab/lab.sh up` on a fresh RHEL 9 image with only `python3.12` installed,
and this is what actually happens:

```
$ lab/lab.sh up
lab: creating virtualenv and installing snmpsim (first run only)...
ERROR: Ignored the following versions that require a different python version: 1.2.0
Requires-Python <4.0,>=3.10; ...
ERROR: Could not find a version that satisfies the requirement snmpsim==1.2.2
```

That's `pip`, inside a venv `lab/lab.sh` just built from `python3` 3.9, correctly
refusing to install a `snmpsim` release that needs 3.10+. The fix isn't a flag to
`lab/lab.sh` — it takes none — it's making plain `python3` resolve to `python3.12`
before running it, without touching the system default RHEL still uses for anything
else:

```
mkdir -p ~/.local/bin
ln -sf /usr/bin/python3.12 ~/.local/bin/python3
export PATH="$HOME/.local/bin:$PATH"
```

Put `~/.local/bin` back on `PATH` (a login shell profile, or just before running
`lab/lab.sh`/`make lab-up` for the session) and `lab/lab.sh up` builds its venv against
3.12 instead. Confirmed end to end against fresh RHEL 8 and RHEL 9 images, as a
non-root user (`lab/lab.sh` refuses to run its responder as root, on purpose): the venv
installs clean, `lab/lab.sh up` reports the agent listening on `127.0.0.1:11161`, and
`snmpget -v2c -c public -Oqv 127.0.0.1:11161 1.3.6.1.2.1.1.1.0` returns the simulated
Catalyst 9300 `sysDescr`, exactly as `docs/08` shows.

## macOS and Debian, briefly

This repository's primary target is RHEL; these are the differences worth knowing if
you're reading this on something else, not a parallel install guide (decision 17).

**macOS** ships net-snmp 5.6.2.1, confirmed on the system `/usr/bin/snmpget` on the
machine this repository was built on. Its `-a`/`-x` help text lists only `MD5\|SHA` and
`DES\|AES` — no `SHA-224` and up, no `AES-192`/`AES-256`. An example built around
`SHA-256` or `AES-256` on this client fails with a flag error (`invalid protocol
specified after -a flag`), not a crypto or credential error; that's worth recognising
for what it is rather than debugging as a connectivity problem. macOS's own `/bin/bash`
is 3.2, which is missing features `tests/test_lab.sh` needs (decision 48); `docs/08`
covers that in full.

**Debian and Ubuntu** ship a client `/etc/snmp/snmp.conf` with a default `mibs :` line
that disables MIB name loading outright. RHEL doesn't carry this file at all, so nothing
above needs to work around it; `docs/07` covers what the line does and how to remove it
on a Debian-family box specifically.
