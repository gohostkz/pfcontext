# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**. CE 2.8.x is not supported.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://raw.githubusercontent.com/gohostkz/pfcontext/builds/packages/pfcontext-0.4.44-freebsd16.pkg
```

Contextualization runs at the next boot; to run it now: `/etc/context.d/ContextOnly`.

[Packages](packages/) · [Checksums](packages/SHA256SUMS) · [What changed](RELEASE_NOTES.md) · [History](pfSense/CHANGELOG.md) · [Upgrade, removal, rollback](pfSense/INSTALL.md) · [Roadmap](pfSense/ROADMAP.md)

> Status: 0.4.44 is a pre-release; the SSH host key replacement (0.4.41) and the reworked disk expansion (0.4.42–0.4.44) are not verified on pfSense. On pfSense CE 2.9.2: interface changes and reboots were checked with 0.4.33–0.4.37, the DHCP/DHCPv6 cleanup of a fresh installation and enabling SSH with 0.4.39. The certificate replacement of 0.4.40 passed after a fresh installation, power-off and start. Switching SSH off and on with `SSH_ENABLE` passed with 0.4.40 (checked in the log). On a clone with new MAC addresses (0.4.40) the context was not applied to the inherited interfaces.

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

`x` is the NIC index in `context.sh` (`0`, `1`, …). Use the same index for all settings for one NIC. For each setting, a non-empty `ETHx_*` value takes precedence over `ETHERNETx_*`. `TYPE` values are case-insensitive.

| Variable | Values | Description |
| --- | --- | --- |
| `ETHx_MAC` / `ETHERNETx_MAC` | MAC address, e.g. `02:00:00:00:00:01` | Identifies the physical NIC. A MAC match is required for role and IP configuration. Virtual interfaces, such as VLANs and bridges, are skipped during matching, and their existing assignments are left unchanged even if they use the same MAC. A `config.xml` with a duplicated interface role rejects the update. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `wan`, `lan` | The first matching NIC to request a free role in `ifconfig -l` order gets it. If the role is already taken, pfcontext assigns an OPT role automatically. Existing WAN or LAN assignments outside the context keep their roles. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `opt1`, `opt2`, … | Values `opt1`–`opt9999`. A requested role is reserved: NICs without a request do not take it. If it is already taken (another NIC asked first, or an assignment outside the context uses it), pfcontext assigns an OPT role automatically. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Empty or omitted | Keeps the NIC’s existing WAN or LAN role if no matched NIC explicitly requests it. In all other cases, pfcontext assigns an OPT role automatically (see below). |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Unrecognized value, e.g. `other`, `opt0`, `opt08` | Logs a warning and assigns an OPT role automatically. |
| `ETHx_IP` / `ETHERNETx_IP` | Static IPv4 address, e.g. `192.0.2.10` | Set `IP` and `MASK` together to add a NIC assignment or move a role to another NIC. If both are omitted, pfcontext keeps the existing configuration for the selected role, if present. **Changing `TYPE` alone can remove the old managed assignment without creating a new one.** |
| `ETHx_MASK` / `ETHERNETx_MASK` | Dotted IPv4 netmask, e.g. `255.255.255.0` | Set together with `IP`. For a `/24` network, enter `255.255.255.0`. |
| `ETHx_GATEWAY` / `ETHERNETx_GATEWAY` | IPv4 address, e.g. `192.0.2.1` | Sets the default gateway for WAN. See `WAN_GATEWAY` under **System** for the fallback. |
| `ETHx_DNS` / `ETHERNETx_DNS` | Space-separated IPv4 or IPv6 addresses | Adds servers to the system DNS list regardless of whether the MAC matches a NIC. Entries with `TYPE=wan` go first. pfcontext removes duplicates and uses up to four servers by default. An invalid address rejects the update. |

**Automatic OPT roles** are bound to the NIC MAC address saved in `config.xml`: a NIC keeps its `optN` when other NICs are added, removed or renamed. Removing a NIC leaves its number free; a new NIC gets the lowest free number. An explicit `TYPE` takes priority.

Do not give two NICs addresses in overlapping subnets: routing becomes ambiguous and access can be lost. pfcontext logs a warning. While pfSense boots, event-triggered runs are queued and the boot service applies the context after the interfaces are set up.

Before pfSense checks interfaces at boot, an early script updates device names in `config.xml` by hardware MAC. It also removes the `optN` assignment of a NIC removed while the VM was off, if the assignment still has its default description (`OPTn`) and its MAC is neither present nor listed in the context. Other interface settings of that assignment are lost; firewall rules, bridge members and other references to it remain and apply to the NIC that takes the number later. A copy of the previous `config.xml` is kept in `/cf/conf/backup/`. pfSense may still ask for interface assignment on the console if WAN or LAN lost its NIC, the context cannot be read, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.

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
| `SSH_ENABLE` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `YES` enables Secure Shell, `NO` disables it (established sessions stay open). Unset or empty: SSH is not touched. Other values only log a warning. |
| `PFCTL` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `NO` **disables** `pf` and keeps it disabled; `YES` enables it. **Unset or empty: `pf` is not touched** (since 0.4.29; earlier versions disabled it). Other values change nothing. An earlier `NO` stays in effect until `YES` or a reboot. |
| `BLOCK_PRIVATE_NETWORKS` | `YES`, `NO` | `YES` | `YES` blocks private networks on WAN. |
| `BLOCK_BOGON_NETWORKS` | `YES`, `NO` | `YES` | `YES` blocks bogon networks on WAN. |
| `RC_RELOAD_IFACE` | `YES`, `NO` | `NO` | `YES` forces an interface restart (done automatically when interfaces change). |
| `RC_RELOAD_ALL` | `YES`, `NO` | `NO` | `YES` forces a full service reload. |
| `FIRST_BOOT` | `YES`, `NO` | `NO` | Reserved: forces the first-boot block, which currently performs no extra actions. |

**Web GUI certificate and SSH host keys:** pfcontext remembers both when it is installed and replaces them once after the next boot, so VMs deployed from one image do not share private keys. Take the image after installing the package and powering off, without a reboot in between. A certificate that is not the pfSense `GUI default` one and host keys changed after the installation are kept; SSH clients will report the new host key. Steps: [golden image](pfSense/INSTALL.md#golden-image-vm-template), [keeping them on one VM](pfSense/INSTALL.md#keep-the-current-certificate-and-ssh-host-keys-one-time).

**LAN DHCP:** on a fresh installation pfcontext once removes the installer defaults: the DHCP server with pool `192.168.1.100`–`192.168.1.199`, and the DHCPv6 server with pool `::1000`–`::2000` together with its router advertisements. Other settings are kept. After that DHCP is yours to configure.

Disk: the root GPT ZFS/UFS partition is expanded automatically; no variables are required. Each run checks the actual disk; for ZFS it also runs `zpool online -e`, which is safe to repeat. Unfinished or failed work is retried by the queue service.

## Build & Test

See [pfSense/INSTALL.md](pfSense/INSTALL.md) for full build, installation, upgrade, rollback, and legacy migration instructions.

```sh
# Build the package and local repo for CE 2.9.x
cd pfSense && ./build-package.sh --target ce29

# Run full isolated regression suite
cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh
```

## Contributors

- [OpenAI Codex](https://github.com/codex) — reviewed interface role selection and updated the network interface documentation.
