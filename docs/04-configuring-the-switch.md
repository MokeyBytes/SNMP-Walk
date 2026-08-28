# 4. Configuring the switch

Before anything in this repository can walk a Catalyst 9300, the switch has to be told to
answer. This lesson configures a Cisco Catalyst 9300 running IOS-XE 17.x for read-only
SNMP: v2c restricted by an ACL, and v3 with authentication and encryption (authPriv). It
also names three failure modes that are easy to hit in production and hard to diagnose
from the symptom alone, because none of the three announces itself as an SNMP problem.

Every direct quotation from Cisco below is verbatim from the IOS-XE 17.12 Catalyst 9300
Network Management Configuration Guide, "Configuring Simple Network Management Protocol":
<https://www.cisco.com/c/en/us/td/docs/switches/lan/catalyst9300/software/release/17-12/configuration_guide/nmgmt/b_1712_nmgmt_9300_cg/configuring_simple_network_management_protocol.html>.
Claims drawn from elsewhere say so where they appear. Three items in this lesson could not
be confirmed against that guide and are labelled **UNVERIFIED** rather than presented as
settled; each label says what would settle it. A fourth item, the per-VLAN MAC-table
technique, rests on a community thread rather than Cisco documentation and carries the
same label for the same reason.

## Enabling the agent at all

SNMP is off by default. Cisco states the condition for turning it on:

> The device requires one of the following global configuration commands configured in
> order to open SNMP UDP ports 161 and 162 and enable the SNMP agent: `snmp-server host`,
> or `snmp-server user`, or `snmp-server community`, or `snmp-server manager`.

Until one of those four commands exists in the running configuration, nothing is
listening on 161 or 162, and every walk in this repository times out.

The default configuration, from the same guide:

| Feature | Default setting |
|---|---|
| SNMP agent | Disabled |
| SNMP trap receiver | None configured |
| SNMP traps | None enabled except the trap for TCP connections (tty) |
| SNMP version | Version 1, if no version keyword is given |
| SNMPv3 authentication | noAuthNoPriv, if no keyword is given |
| SNMP notification type | All notifications, if no type is specified |

One consequence follows directly from that table: a v3 user created without an explicit
security level defaults to noAuthNoPriv, no authentication and no encryption. That is very
likely not what an auditor wants from an authPriv example. The examples below say their
version and security level explicitly rather than relying on the default.

## Read-only SNMPv2c, restricted by an ACL

A community string is a plaintext password sent on every request and every response. It
is not hashed, salted, or encrypted at any layer SNMPv2c defines. Cisco's own description
of the two community roles makes no mention of transport protection:

> Read-only (RO) - Gives all objects in the MIB except the community strings read access
> to authorized management stations, but does not allow write access.
> Read-write (RW) - Gives all objects in the MIB read and write access to authorized
> management stations, but does not allow access to the community strings.

This repository configures **RO only**. It never configures RW, and no example anywhere
in it does either. A community string in cleartext should never also carry write access
to the device.

Because the string travels in cleartext, restricting who may present it is not optional.
Anyone who can capture a packet on the path between the polling host and the switch reads
the community string in plain sight; an ACL is what stands between that capture and actual
access. Cisco confirms the string is only half the story: "the community string
definitions on the NMS must match at least one of the three community string definitions
on the device," and the ACL is what confines which NMS gets to try.

The exact CLI below is **UNVERIFIED against this platform's own configuration guide**. The
guide names `snmp-server community` only as one of the commands that opens SNMP UDP ports;
the harvested section does not show its syntax. What follows is the standard IOS-XE form
for a community restricted by a standard ACL, generically correct across the product line.
Confirm it against the SNMP configuration section of the guide for your running release,
or against `show running-config` on a lab device, before relying on it.

```
ip access-list standard SNMP-RO-HOSTS
 permit host 10.0.0.5
 permit host 10.0.0.6
 deny any log

snmp-server community <RO-COMMUNITY-STRING-PLACEHOLDER> RO SNMP-RO-HOSTS
```

`<RO-COMMUNITY-STRING-PLACEHOLDER>` is a placeholder, not a value to paste. Secrets do not belong in configuration pasted from a tutorial.
Generate a string of your own, and keep it out of anything that reaches version control.

## SNMPv3 authPriv

SNMPv3 is the version this repository documents as the default, because it is the only
one of the three with a real security model: per-user authentication, per-user
encryption, and no cleartext secret on the wire. `authPriv` means both authentication and
privacy (encryption) are required for that user.

### Configure the stack engine ID before creating any v3 user

**This is the single most consequential thing in this lesson, and it must be done before
any SNMPv3 user is created, not after.**

An SNMPv3 user's credentials are not stored as a password. Cisco explains the mechanism
directly:

> Changing the value of the SNMP engine ID has significant results. A user's password
> (entered on the command line) is converted to an MD5 or SHA security digest based on the
> password and the local engine ID. The command-line password is then destroyed, as
> required by RFC 2274. Because of this deletion, if the value of the engine ID changes,
> the security digests of SNMPv3 users become invalid, and you need to reconfigure SNMP
> users by using the snmp-server user username global configuration command. Similar
> restrictions require the reconfiguration of community strings when the engine ID
> changes.

Read that again with a stack in mind. The plaintext password only ever exists for the
instant it takes to derive that digest, and the digest is bound to whichever engine ID was
active at that moment. On a stacked Catalyst 9300 the local engine ID is derived from the
active switch. Cisco's restrictions section names exactly the two events that change which
switch is active:

> SNMPv3 authentication is not supported in the following scenarios:
> - If there is a change in the switch priority followed by stack reload.
> - If a device with a lower MAC address is added to the stack, the device will be elected
>   as the active switch if all the switches in the stack have the same priority.

Either event re-derives the engine ID. Every v3 user's digest was computed against the old
one, so every v3 user's authentication silently starts failing after a stack-member
swap or a priority change that had nothing to do with SNMP on its face. Nobody touched the
`snmp-server user` line, and the operator debugging it has no reason to look there first.

The fix Cisco gives is procedural, and the order is the entire fix:

> To avoid SNMPv3 authentication failure, you should manually configure SNMP engineID on
> the device before SNMPv3 user configuration. With this, the user can manage and
> administer the device as the user is tied to the engineID.

```
! Do this BEFORE any snmp-server user command exists.
snmp-server engineID local <24-CHARACTER-ENGINE-ID-STRING>
```

Pin the engine ID with `snmp-server engineID local` before creating any SNMPv3 user, and
that engine ID no longer moves when the active switch does, because it is no longer
derived from the active switch at all. Every v3 user created afterward is tied to the
fixed value, not to whichever member happened to win the last election. If a v3 user was
already configured before the engine ID was pinned, that user's digest was derived from
the old, member-dependent engine ID and must be reconfigured with `snmp-server user`
after pinning. The guidance above is for new deployments; existing ones need that one
extra step to catch up.

The engine ID string itself:

> The engineid-string is a 24-character ID string with the name of the copy of SNMP. You
> need not specify the entire 24-character engine ID if it has trailing zeros. Specify only
> the portion of the engine ID up to the point where only zeros remain in the value.

Cisco's own example: `snmp-server engineID local 1234` configures `123400000000000000000000`.

### An unverified read-only view

The group example below reads through a named view rather than the whole MIB, so define
that view first. The configuration guide section harvested for this lesson does not
include the `snmp-server view` command; that command lives in a different part of the
guide that was not part of this harvest. The syntax below is the standard IOS-XE form used
generically across the product line, and it is presented **UNVERIFIED against this
platform's own guide**. Before relying on it, confirm the exact syntax and behaviour
against the view-configuration section of the Catalyst 9300 Network Management
Configuration Guide for your running release, or against `show running-config` on a lab
device.

```
snmp-server view AUDIT-VIEW 1.3.6.1.2.1.1 included
snmp-server view AUDIT-VIEW 1.3.6.1.2.1.2 included
snmp-server view AUDIT-VIEW 1.3.6.1.2.1.31 included
```

Those three subtrees are `system` (sysDescr and friends), the `interfaces` group (which
contains `ifTable`), and `ifMIB` (which contains `ifXTable`: `ifName`, `ifHCInOctets`, and
the other high-capacity interface columns). That is the minimum a port audit needs to
identify and count on an interface. The group example below references `AUDIT-VIEW` as its
`read` view.

### Group and user syntax

Exact syntax from the configuration guide:

```
snmp-server group group-name { v1 | v2c | v3 { auth | noauth | priv} } [ read readview]
  [ write writeview] ...

snmp-server user username group-name { remote host [ udp-port port] } { v1 [ access access-list]
  | v2c [ access access-list] | v3 [ encrypted] [ access access-list] [ auth { md5 | sha}
  auth-password] } [ priv { des | 3des | aes { 128 | 192 | 256} } priv-password]
```

A working authPriv example, engine ID already pinned as above:

```
snmp-server group AUDIT-RO v3 priv read AUDIT-VIEW

snmp-server user auditor AUDIT-RO v3 auth sha <AUTH-PASSPHRASE-PLACEHOLDER> priv aes 128 <PRIV-PASSPHRASE-PLACEHOLDER>
```

Both placeholders are exactly that. Generate real passphrases yourself; do not commit
them, and do not put them where a tutorial reader would copy them verbatim.

When configuring a group, Cisco also advises against setting a notify view by hand:

> When configuring an SNMP group, do not specify a notify view. The snmp-server host
> global configuration command auto-generates a notify view for the user and then adds it
> to the group associated with that user. Modifying the group's notify view affects all
> users associated with that group.

This repository does not configure trap receivers (out of scope by decision), so a read
view is the only one a polling-only group needs.

### Why the auth and priv choices above are SHA-1 and AES-128, specifically

**This is the switch's ceiling, not a limitation of your tooling.**

Cisco's own syntax table for `snmp-server user`, quoted above, lists authentication as
`auth { md5 | sha}`: MD5 or SHA only. There is no SHA-2 keyword, no `sha-224`,
`sha-256`, `sha-384`, or `sha-512`, anywhere in that syntax. A modern workstation's SNMP
client may well offer SHA-224 through SHA-512, because the client-side library supports
RFC 7860. It does not matter: the switch never advertises anything past SHA-1, and there
is no v3 user configuration on this platform that asks for more.

The security table for SNMPv3 on this platform confirms the privacy side allows more
choices than the auth side:

> SNMPv3 | authPriv | MD5 or SHA | Data Encryption Standard (DES) or Advanced Encryption
> Standard (AES) | ... AES 128-bit, 192-bit, or 256-bit encryption.

So AES-192 and AES-256 are present in the `priv` keyword on this platform, and it is
tempting to reach for the strongest one. Don't, for a specific reason: Cisco's AES-192 and
AES-256 use a non-standard key localisation scheme, one that a standards-conforming SNMP
client does not implement the same way. The practical result is not a clean error. It is a
privacy operation that runs, produces garbage on decryption, and looks exactly like a
wrong passphrase, while the passphrase is correct and the authentication step, SHA-1,
already succeeded. Diagnosing that from the client side alone, with no visibility into
which key-localisation variant either end used, wastes real time on a problem that is not
actually about credentials.

**SHA-1 for authentication and AES-128 for privacy is the interoperable choice against
this platform.** SHA-1 is the strongest authentication algorithm the switch's own syntax
offers, so there is no stronger option being left on the table. AES-128 is the one privacy
option that both a standards-conforming client and this switch derive the same way. Both
choices above use exactly that pair.

### `snmp ifmib ifindex persist`, unverified

Keeping `ifIndex` numbering stable across a reload uses `snmp ifmib ifindex persist` in
global configuration mode. This command was not part of the harvested configuration
guide; it comes from a command reference rather than the guide itself, at medium
confidence. It is presented here **UNVERIFIED against this platform's own configuration
guide**. Confirm it against the Catalyst 9300 Command Reference for your running release,
or against `show running-config` on a lab device, before depending on it.

```
snmp ifmib ifindex persist
```

Even with this enabled, see the warning below before treating `ifIndex` as a durable
identifier for anything you plan to compare across two audit runs.

## Neither ifIndex nor entPhysicalIndex is a stable key

**Do not join two audit runs, taken at different times, on `ifIndex` or on
`entPhysicalIndex`. Neither one is guaranteed to mean the same thing twice.**

For `ifIndex`, Cisco explains the mechanism directly:

> The SNMP agent's IF-MIB module comes up shortly after reboot. As various physical
> interface drivers are initialized they register with the IF-MIB module, essentially
> saying "Give me an ifIndex number". The IF-MIB module assigns the next available ifIndex
> number on a first-come-first-served basis. That is, minor differences in driver
> initialization order from one reboot to another can result in the same physical
> interface getting a different ifIndex number than it had before the reboot (unless
> ifIndex persistency is enabled of course).

First-come-first-served means exactly what it says: nothing about which interface gets
which number is guaranteed by identity, only by initialization order, and that order can
shift between two reboots of the same hardware for reasons that have nothing to do with
the interface itself.

`entPhysicalIndex` has the identical failure shape for physical entities, and Cisco
states it just as plainly:

> Each entity is identified by a unique index number-entPhysicalIndex that is used to
> access information about the entity in current and other MIBs. An online insertion and
> removal (OIR) of the entity results in the entity being assigned the next available
> entPhysicalIndex number, irrespective of whether a new entity is inserted or an existing
> entity is reinserted.

Read that last clause carefully: it applies "irrespective of whether a new entity is
inserted or an existing entity is reinserted." Pull the exact same transceiver out and put
it back in, and it can come back with a different `entPhysicalIndex` than it had before.
There is no notion of "this is the same physical thing I saw last time" anywhere in the
index assignment.

An audit that compares this week's walk against last month's walk, to answer questions
like "did this port's error count change" or "is this the same transceiver," must join on
something that survives a reboot or an OIR event. That means the switch's own serial number
for entities, and `ifName` or `ifAlias` for interfaces. Never `ifIndex` and never
`entPhysicalIndex` as the primary key across two points in time. `ifIndex` and
`entPhysicalIndex` remain exactly the right keys to use *within* a single walk, where every
value comes from one consistent snapshot; the instability only bites when a value from one
run is compared against a value from another.

## Per-VLAN MAC-table access, unverified

The Catalyst 9300's bridge MAC-address table is per-VLAN under the hood, which is a
different structure than a single flat `dot1dTpFdbTable`. A widely repeated Cisco
technique addresses one VLAN's table at a time by encoding the VLAN into the SNMP request
itself rather than into the OID:

- SNMPv2c: append the VLAN to the community string, `community@vlan`, e.g.
  `-c public@100`.
- SNMPv3: use the VLAN as the context name, `context vlan-<id>`, e.g. `-n vlan-100`
  (net-snmp's `-n` flag sets the SNMPv3 context).

This is **UNVERIFIED on this platform.** The command syntax is confirmed generic,
consistent across multiple Cisco platforms and IOS releases, but there is no
primary-source confirmation from Cisco's own Catalyst 9300 documentation that it still
works on this platform and this IOS-XE release; the only source found for it was a
community thread, not a Cisco configuration guide. Confirm it against a lab device before
depending on it for a production MAC-table audit: walk `dot1dTpFdbPort` once with the
plain community string or context, and once with a VLAN appended, and compare row counts.

## Operational commands

Three commands from the configuration guide are worth knowing before running any audit
from this repository against a real switch:

- `show snmp stats hosts` lists the SNMP manager requests currently queued against the
  device.
- `clear snmp stats hosts` clears that queue.
- `snmp mib flash cache` prefetches the Flash file listing into a local cache. Cisco
  states this directly for the Flash MIB:

  > It is mandatory to use the snmp mib flash cache command to perform a Flash MIB walk.
  > The snmp mib flash cache command will prefetch all the files into the local Flash MIB
  > cache. Since the 100 file limitation has been removed the Flash MIB walk to retrieve
  > the files will take longer.

  Two separate facts follow from that. First, `snmp mib flash cache` is mandatory: skip it
  and a Flash MIB walk against this platform does not work at all. Second, even after
  running it, expect the walk itself to take a while, because the 100-file cap that used to
  bound each partition's listing has been removed and the walk now fetches every file.

Cisco also names one specific object that exists in a published MIB but is not
implemented on this product:

> We recommend that the SNMP Manager exclude the ciscoFlashFileDate MIB object from its
> query, to avoid performance related issues. This is because, though the
> ciscoFlashFileDate object is published in the MIB, it is not supported on the product.

This is the vendor's own statement of the principle every script in this repository
follows: an object's presence in a MIB module is not evidence it is implemented on this
switch. Probe for it; never assume it.

## What this repository never configures

Every example above is read-only: `RO` on the v2c side, a `read` view with no
corresponding `write` view on the v3 side. This repository does not configure a
community string with write access anywhere, on any switch, in any example. A
tutorial repository that shows a working write path invites a reader to paste it into a
production device they only meant to audit. If your own environment genuinely needs SNMP
write access, that is a decision to make deliberately on its own device, not something to
copy from a read-only audit tutorial.
