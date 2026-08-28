# 7. MIB files on your workstation

Every script in this repository addresses objects by their numeric OID. That's
deliberate, not an oversight: a numeric OID needs nothing installed to work, so
every example here runs on a locked-down jump box with no MIB files present at all.
What a MIB file buys you is a name instead of a number in the output you read,
`cswSwitchRole` instead of `1.3.6.1.4.1.9.9.500.1.2.1.1.3`. That's worth having. It's
a convenience for you, the reader, not a dependency of anything this repository runs.

This lesson covers how net-snmp finds MIB files, where to get Cisco's, and why this
repository ships a script that fetches them instead of a folder that contains them.

## The difference a MIB file makes

Walk the lab with net-snmp's own defaults, before this repository's fetch script has
done anything:

```
$ snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.4.1.9.9.500.1.2.1.1.3
SNMPv2-SMI::enterprises.9.9.500.1.2.1.1.3.1000 = INTEGER: 1
SNMPv2-SMI::enterprises.9.9.500.1.2.1.1.3.2000 = INTEGER: 4
```
[SIMULATED - snmpsim fixture, not a hardware capture]

That `SNMPv2-SMI::enterprises` prefix isn't baked into the net-snmp binary. It's read
from `SNMPv2-SMI`, a standard MIB file, and it shows up here because RHEL's
`net-snmp-libs` package already installed it before you ran anything (see "Where the
MIB files actually come from," below, for the other 67). Set `MIBS=""` to turn that
off and see what a workstation with no MIB files at all, not even the standard ones,
would show for the same walk:

```
$ MIBS="" snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.4.1.9.9.500.1.2.1.1.3
iso.3.6.1.4.1.9.9.500.1.2.1.1.3.1000 = INTEGER: 1
iso.3.6.1.4.1.9.9.500.1.2.1.1.3.2000 = INTEGER: 4
```
[SIMULATED - snmpsim fixture, not a hardware capture]

Either way, what's still bare numbers is `9.9.500.1.2.1.1.3` itself and the raw `1`
and `4` values. Nothing standard defines those: they're Cisco's own
`CISCO-STACKWISE-MIB`, and no package installs that for you. Fetch the modules that
define it and point net-snmp at them, and the same walk against the same agent reads
differently:

```
$ mibs/fetch-mibs.sh CISCO-SMI CISCO-TC ENTITY-MIB CISCO-STACKWISE-MIB
fetch-mibs: CISCO-SMI -> /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-SMI.my
fetch-mibs: CISCO-TC -> /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-TC.my
fetch-mibs: ENTITY-MIB -> /home/you/snmp-walk-tutorial/mibs/downloaded/ENTITY-MIB.my
fetch-mibs: CISCO-STACKWISE-MIB -> /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-STACKWISE-MIB.my
fetch-mibs: point net-snmp at these with, e.g.:
  MIBDIRS="+/home/you/snmp-walk-tutorial/mibs/downloaded" MIBS="+CISCO-SMI:CISCO-TC:ENTITY-MIB:CISCO-STACKWISE-MIB" snmpwalk ...

$ MIBDIRS="+$(pwd)/mibs/downloaded" MIBS="+CISCO-STACKWISE-MIB" \
    snmpwalk -v2c -c public 127.0.0.1:11161 1.3.6.1.4.1.9.9.500.1.2.1.1.3
CISCO-STACKWISE-MIB::cswSwitchRole.1000 = INTEGER: master(1)
CISCO-STACKWISE-MIB::cswSwitchRole.2000 = INTEGER: standby(4)
```
[SIMULATED - snmpsim fixture, not a hardware capture; the destination directory is
this transcript's own, run from `/home/you/snmp-walk-tutorial` — yours will show
wherever you cloned the repository, because `fetch-mibs.sh` always logs the absolute
path it wrote to]

Same agent, same OID, same bytes on the wire. Nothing about the switch or the walk
changed. What changed is that net-snmp can now look `cswSwitchRole` up, and can look
up that `1` means `master` and `4` means `standby` for that object specifically,
rather than for objects in general.

`cswSwitchRole` is `CISCO-STACKWISE-MIB`'s per-member stack role, cited in
`reference/oids.csv`. `master`/`standby` is the MIB's own enumeration; modern
IOS-XE CLI calls the same roles active/standby, a naming mismatch worth knowing
about rather than a bug in either the switch or this walk.

## Four things had to be fetched for one name to resolve

`CISCO-STACKWISE-MIB` `IMPORTS` from `ENTITY-MIB`, `CISCO-TC`, and `CISCO-SMI`, plus
`IF-MIB` and `SNMP-FRAMEWORK-MIB`, which most net-snmp builds already ship (both were
present on the machine this was tested on, without fetching either). Fetching
`CISCO-STACKWISE-MIB` on its own, without those three missing ones, gets you a module
net-snmp can't compile:

```
$ mibs/fetch-mibs.sh CISCO-STACKWISE-MIB
fetch-mibs: CISCO-STACKWISE-MIB -> /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-STACKWISE-MIB.my
fetch-mibs: point net-snmp at these with, e.g.:
  MIBDIRS="+/home/you/snmp-walk-tutorial/mibs/downloaded" MIBS="+CISCO-STACKWISE-MIB" snmpwalk ...

$ MIBDIRS="+$(pwd)/mibs/downloaded" MIBS="+CISCO-STACKWISE-MIB" \
    snmptranslate -On CISCO-STACKWISE-MIB::cswSwitchRole
MIB search path: /home/you/.snmp/mibs:/usr/share/snmp/mibs:/home/you/snmp-walk-tutorial/mibs/downloaded
Cannot find module (ENTITY-MIB): At line 25 in /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-STACKWISE-MIB.my
Cannot find module (CISCO-TC): At line 35 in /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-STACKWISE-MIB.my
Cannot find module (CISCO-SMI): At line 37 in /home/you/snmp-walk-tutorial/mibs/downloaded/CISCO-STACKWISE-MIB.my
... (every object in the module then fails to link, one "Cannot adopt OID" line
    each, cascading from those three missing imports) ...
CISCO-STACKWISE-MIB::cswSwitchRole: Unknown Object Identifier
```
[Captured against RHEL 9's own net-snmp 5.9.1; the exact wording and line numbers of
`snmptranslate`'s cascade can vary by version, but the shape — three missing-module
errors, then everything downstream of them failing to link — does not]

This is a real, general gotcha, not specific to this one MIB: net-snmp resolves a
name by parsing the module that declares it, and that module's `IMPORTS` clause names
every other module it needs parsed too, transitively, before any of it links up. A
MIB file that quotes `IMPORTS` from other modules is naming its own dependencies, the
same way a source file's own `import` statements do, and skipping one breaks the
build the same way. `fetch-mibs.sh` fetches exactly the module names you give it and
nothing else; if a name it needs isn't among them, resolution fails the same way it
would with a hand-copied file. Open the module you fetched, or open it in the browser
at Cisco's own repository, read its `IMPORTS` clause, and fetch what it names too.

## `MIBS`, `MIBDIRS`, and the flags that mean the same thing

net-snmp finds MIB files two ways, and each has an environment-variable form and a
command-line form:

| What it says | Environment variable | Flag | `snmp.conf` directive |
|---|---|---|---|
| Which directories to search | `MIBDIRS` | `-M` | `mibdirs` |
| Which modules to load by name | `MIBS` | `-m` | `mibs` |

A leading `+` on `MIBDIRS` or `MIBS` (env var or flag, either one) adds to the
default search path or the default module list instead of replacing it. Without the
`+`, you're on your own for every standard module net-snmp would otherwise have
loaded for you, which is why every example above writes `MIBDIRS="+..."` rather than
`MIBDIRS="..."`.

Precedence, highest first: a command-line flag (`-m`, `-M`) beats an environment
variable (`MIBS`, `MIBDIRS`), which beats the same directive in `snmp.conf`
(`mibs`, `mibdirs`). All three exist so you can set a default once in `snmp.conf`,
override it for a session with an environment variable, and override that again for
one invocation with a flag.

`snmp.conf` is read from a system-wide location and then from `~/.snmp/snmp.conf`,
per user, with the per-user file able to override the system one. Which system
location depends on how net-snmp was built; `net-snmp-config --snmpconfpath` prints
the exact search order for the copy you have installed.

## RHEL ships no client `snmp.conf` at all

On RHEL, `dnf install net-snmp-utils` gives you the client tools and no
`/etc/snmp/snmp.conf`. Verified directly against Red Hat's own container images for
8.10, 9.8, and 10.2: none of the three ships one. With nothing there to say
otherwise, net-snmp's own default behavior applies, and MIB name resolution works
out of the box for whatever modules are already on disk.

**A note for anyone coming from Debian.** Debian and Ubuntu's `snmp` package does
ship a client `snmp.conf`, and its default `mibs :` line disables MIB loading
outright, empty argument and all, no matter what files exist under `MIBDIRS`. If
you've hit this before on a Debian box, or you read about it online and are
expecting to hit it here, you won't: it's a Debian packaging default, not a net-snmp
default, and RHEL, this repository's primary target, doesn't carry it. Fixing it on
Debian means editing `/etc/snmp/snmp.conf` and commenting out that line.

## Where the MIB files actually come from in 2026

Standard, non-Cisco MIBs are usually already on disk. RHEL's `net-snmp-libs`
package, pulled in automatically by `dnf install net-snmp-utils`, installs 68 MIB files
under `/usr/share/snmp/mibs`, covering `IF-MIB`, `SNMPv2-MIB`, and the rest of the
IETF-standard set most walks need. Check what's already there before fetching
anything, with `ls /usr/share/snmp/mibs`. When a module genuinely isn't shipped, its
source is the RFC that defines it, plain text, no login required, at
`https://www.rfc-editor.org/rfc/rfc<NNNN>.txt`.

Cisco's own MIB lookup tools are behind a login now. The SNMP Object Navigator and
MIB Locator, the tools most older tutorials point at, both sit behind Cisco.com SSO.
`ftp://ftp.cisco.com/pub/mibs/`, the FTP server tutorials from before that point at
instead, was decommissioned on October 15, 2022, and answers nothing. Neither is a
working citable source for this repository, or a working path for you (decision 10).

What replaced them is Cisco's own GitHub repository. `github.com/cisco/cisco-mibs`
is Cisco's own, verified-organization mirror, kept current, and it's what
`reference/oids.csv` cites for every Cisco-proprietary object in this repository.
`fetch-mibs.sh` pulls from it directly, at
`https://raw.githubusercontent.com/cisco/cisco-mibs/main/v2/<MODULE>.my`.

None of that makes a published support list proof of anything. Cisco publishes a
per-platform list of which MIBs a given platform supports, and it's worth reading,
but it documents what a vendor wrote down, not what a switch actually answers: the
Catalyst 9300's own list omits CDP and VTP entirely, while the Catalyst 9400's list,
generated by the same tool from the same repository, includes both, and the 9300
plainly supports both in the field. `reference/mib-support-notes.md` goes through
why in detail. The scripts in this repository probe the agent for what it actually
implements rather than trusting any list, published or not (decision 16). Carry that
same instinct into your own estate.

## Why this repository fetches instead of shipping a `mibs/` folder full of files

Cisco's MIB repository carries no `LICENSE` file. Not a restrictive one, not a
permissive one: none. GitHub's own API confirms it (`license: null`), and there's no
license text anywhere in the repository to read instead. That means Cisco hasn't
granted redistribution rights to that content explicitly, to anyone, including a
teaching repository that would otherwise just copy a folder of `.my` files into its
own tree and call it done.

So this repository doesn't. `mibs/fetch-mibs.sh` downloads named modules from
Cisco's own URL, at your own request, when you run it, and every file it writes
lands under a gitignored directory (`mibs/downloaded/` by default), never committed.
That means this repository distributes none of Cisco's content: whatever governs
your use of a file you fetch straight from Cisco's own repository is between you
and Cisco, exactly as it would be if you'd browsed there yourself and downloaded it
by hand (decision 19).

This is worth carrying past this repository. A tutorial or a tool that vendors
copies of vendor MIB files is making a redistribution decision, usually without
meaning to, and usually without checking whether the source it copied from actually
granted one. Fetching at the point of use, from the vendor's own URL, sidesteps the
question instead of getting the answer wrong.

## Using `mibs/fetch-mibs.sh`

```
mibs/fetch-mibs.sh [-d DIR] [--force] MODULE [MODULE...]
```

Each `MODULE` is a bare module name, case-sensitive, matching Cisco's own file
naming: `CISCO-STACKWISE-MIB`, not `cisco-stackwise-mib`. Letters, digits, `.`, `_`
and `-` only, checked before the name becomes a path or a URL; anything else is
refused immediately with its own exit status (3), never handed to the filesystem or
the network. The script fetches `<MODULE>.my` from Cisco's repository, checks that
what came back actually declares the module you asked for and looks like MIB source,
and installs it as `DIR/<MODULE>.my`. `DIR` defaults to `mibs/downloaded`, next to
the script.

**What "looks like MIB source" means, concretely.** A real module opens with
`<NAME> DEFINITIONS ::= BEGIN` and closes with a lone `END` line, per RFC 2578 §3.2.
The script checks for both before it keeps anything, so a 404 page, a rate-limit
notice served with an HTTP 200 status, or a connection cut off mid-download all get
rejected and leave nothing installed, rather than shipping a text file that looks
like a MIB module to `ls` and isn't one to net-snmp.

**Offline fails clearly, not confusingly.** A DNS failure or a connection that
never connects is reported as exactly that, distinct from a module name that Cisco's
repository doesn't have (an HTTP 404), which is again distinct from a module whose
content failed the shape check above. Three different failures, three different
messages, so the fix is obvious from the output instead of a guess.

**Re-running is always safe.** A module already installed is left alone; running
`fetch-mibs.sh` again with the same names does nothing further. `--force`
re-downloads and replaces it. Nothing this script does can corrupt an
already-installed file: every download lands in a temp file first and is only moved
into place once it passes the shape check.

## Putting it together

```
mibs/fetch-mibs.sh CISCO-SMI CISCO-TC ENTITY-MIB CISCO-STACKWISE-MIB
MIBDIRS="+$(pwd)/mibs/downloaded" MIBS="+CISCO-STACKWISE-MIB" \
    snmpwalk -v2c -c public <switch>:161 1.3.6.1.4.1.9.9.500.1.2.1.1.3
```

Or skip all of it. Every audit and every recipe in this repository already addresses
its objects numerically, on purpose, so none of the above changes whether anything
here works. It only changes whether the number you're staring at reads back as a
name.
