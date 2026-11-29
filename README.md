# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.8.x (FreeBSD 15 amd64)** and **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.4.29/pfcontext-0.4.29-freebsd16.pkg
```

For CE 2.8.x (not tested on a real system) use `freebsd15` instead of `freebsd16`. Contextualization runs at the next boot; to run it now: `/etc/context.d/ContextOnly`.

[Checksums](https://github.com/gohostkz/pfcontext/releases/download/v0.4.29/SHA256SUMS) · [What changed](RELEASE_NOTES.md) · [History](pfSense/CHANGELOG.md) · [Upgrade, removal, rollback](pfSense/INSTALL.md)

> Status: 0.4.29 is a pre-release. Versions 0.4.27–0.4.28 were tested on real pfSense CE 2.9.2; the 0.4.29 change is covered by automated tests only. DNS change and clean installation have not been verified. CE 2.8.x has not been tested on a real system.

## Purpose

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`iso9660/CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion without modifying `/etc/rc.initial`.

## Context variables (`context.sh`)

### Example

OpenNebula VM template. With `NETWORK="YES"` OpenNebula generates `ETHx_MAC`, `ETHx_IP`, `ETHx_MASK` and the other per-NIC values; the interface roles are added by hand:

```text
CONTEXT = [
  NETWORK        = "YES",
  ETHERNET0_TYPE = "wan",
  ETHERNET1_TYPE = "lan",
  SET_HOSTNAME   = "fw01",
  SSH_PUBLIC_KEY = "$USER[SSH_PUBLIC_KEY]",
  PASSWORD       = "change-me" ]
```

### Network interfaces

`x` is the interface index in the context (`0`, `1`, …). Variables with the same index describe the same NIC. Every variable may be written as `ETHx_*` or `ETHERNETx_*`; if both are set and non-empty, `ETHx_*` wins.

| Variable | Values | Behaviour |
| --- | --- | --- |
| `ETHx_MAC` / `ETHERNETx_MAC` | MAC address | **Required.** Finds the physical NIC. Without a matching MAC the other variables of this index are not applied. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `wan`, `lan`, `opt1`, `opt2`, … (case-insensitive) | pfSense role of the NIC, see below. |
| `ETHx_IP` / `ETHERNETx_IP` | IPv4 address | Static address. Set together with `MASK`. DHCP cannot be requested through the context. |
| `ETHx_MASK` / `ETHERNETx_MASK` | dotted netmask, e.g. `255.255.255.0` | Prefix length (`24`) is not accepted. |
| `ETHx_GATEWAY` / `ETHERNETx_GATEWAY` | IPv4 address | Default gateway; applied only for the WAN interface. |
| `ETHx_DNS` / `ETHERNETx_DNS` | space-separated IPv4/IPv6 addresses | DNS servers of all interfaces are merged, WAN first, duplicates removed, at most 4 used. One invalid address refuses the update. |

`TYPE` values:

| Value | Result |
| --- | --- |
| `wan` | The NIC becomes WAN. |
| `lan` | The NIC becomes LAN. |
| `optN` (`opt1`, `opt2`, …) | The NIC becomes `OPTN`; if that name is taken, the next free one. |
| not set | A NIC that is already WAN or LAN keeps its role, unless another NIC explicitly requests it; otherwise the next free `OPTN`. |
| second `wan` or `lan`, or any other value | The next free `OPTN`. |

- With several requests for the same role, the first NIC in system order gets it.
- If neither `IP` nor `MASK` is set, the settings of an existing interface are kept; a new interface is not created.
- An interface previously managed by the context whose NIC or role is no longer present is removed from the configuration. Unrelated and virtual interfaces (VLAN, bridge, VPN, …) are not touched.

### System

| Variable | Values | Behaviour |
| --- | --- | --- |
| `SET_HOSTNAME` | letters, digits, `-`, `.` | Sets the system hostname. |
| `WAN_GATEWAY` | IPv4 address | Used only when the WAN interface has no `GATEWAY`. |
| `PASSWORD` | up to 72 bytes | `admin` password. |
| `PASSWORD_ROOT` | up to 72 bytes | Same as `PASSWORD` and overrides it. |
| `SSH_PUBLIC_KEY` | one OpenSSH key per line | Keys are only **added** to `config.xml` and `authorized_keys`; nothing is removed. A key deleted in the WebGUI returns while it stays here. One invalid or conflicting line refuses the whole update. |

### Firewall and services

| Variable | Values | Default | Behaviour |
| --- | --- | --- | --- |
| `PFCTL` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `NO` **disables** `pf` and keeps it disabled; `YES` enables it. **Unset or empty: `pf` is not touched** (since 0.4.29; earlier versions disabled it). Other values change nothing. An earlier `NO` stays in effect until `YES` or a reboot. |
| `BLOCK_PRIVATE_NETWORKS` | `YES`, `NO` | `YES` | `YES` blocks private networks on WAN. |
| `BLOCK_BOGON_NETWORKS` | `YES`, `NO` | `YES` | `YES` blocks bogon networks on WAN. |
| `RC_RELOAD_IFACE` | `YES`, `NO` | `NO` | `YES` forces an interface restart (done automatically when interfaces change). |
| `RC_RELOAD_ALL` | `YES`, `NO` | `NO` | `YES` forces a full service reload. |
| `FIRST_BOOT` | `YES`, `NO` | `NO` | Reserved: forces the first-boot block, which currently performs no extra actions. |

Disk: the root GPT ZFS/UFS partition is expanded automatically; no variables are required.

## Build & Test

See [pfSense/INSTALL.md](pfSense/INSTALL.md) for full build, installation, upgrade, rollback, and legacy migration instructions.

```sh
# Build packages and local repos for both CE 2.8.x and CE 2.9.x
cd pfSense && ./build-package.sh

# Run full isolated regression suite
cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh
```
