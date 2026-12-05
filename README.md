# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**. CE 2.8.x is not supported.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.5.04/pfcontext-0.5.04-freebsd16.pkg
```

Contextualization runs at the next boot; to run it now: `/etc/context.d/ContextOnly`.

[Packages](packages/) · [Checksums](packages/SHA256SUMS) · [What changed](RELEASE_NOTES.md) · [History](pfSense/CHANGELOG.md) · [Upgrade, removal, rollback](pfSense/INSTALL.md) · [Roadmap](pfSense/ROADMAP.md)

> Status: 0.5.04 is a release (it changes only `pfcontext-golden-image`: the logs are emptied and `--clean-backups` is new; checked on CE 2.9.2 with one template and one clone: no template logs or backups in the clone); the early network context and `pfcontext-golden-image` (0.5.01–0.5.02) passed a native check on CE 2.9.2 with 0.5.02 (one template, two clones), the roles from `WAN_IF`/`LAN_IF` matched by `ETHx_MAC` (checked with 0.5.02), and the strict format of 0.5.03 with an ignored wrong `WAN_IF` (checked on one clone), while the role conflicts of 0.5.03, matching by the permanent address `hwaddr` of an applied `spoofmac` (0.4.45), the SSH host key replacement (0.4.41) and the reworked disk expansion (0.4.42–0.4.44) are not verified on pfSense. On pfSense CE 2.9.2: interface changes and reboots were checked with 0.4.33–0.4.37, the DHCP/DHCPv6 cleanup of a fresh installation and enabling SSH with 0.4.39. The certificate replacement of 0.4.40 passed after a fresh installation, power-off and start. Switching SSH off and on with `SSH_ENABLE` passed with 0.4.40 (checked in the log). On a clone with new MAC addresses (0.4.40) the context was not applied to the inherited interfaces.

## Purpose

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (the device `/dev/cd0`, label `CONTEXT`; the `devd` rule reacts to `iso9660/CONTEXT`, a context ISO on another device such as `/dev/cd1` is not read) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion without modifying `/etc/rc.initial`.

## Context variables (`context.sh`)

### Example

OpenNebula VM template. With `NETWORK="YES"` OpenNebula generates the `ETHx_*` values of every NIC; pfcontext applies only `ETHx_MAC`, `ETHx_IP`, `ETHx_MASK`, `ETHx_GATEWAY` and `ETHx_DNS` of them (see **All OpenNebula context variables**); the interface roles are added by hand:

```text
CONTEXT = [
  NETWORK        = "YES",
  WAN_IF         = "ETH0",
  LAN_IF         = "ETH1",
  SET_HOSTNAME   = "fw01",
  SSH_PUBLIC_KEY = "$USER[SSH_PUBLIC_KEY]",
  PASSWORD       = "change-me" ]
```

### Network interfaces

`x` is the NIC index in `context.sh` (`0`, `1`, …). Use the same index for all settings for one NIC. For each setting, a non-empty `ETHx_*` value takes precedence over `ETHERNETx_*`. `TYPE` values are case-insensitive.

| Variable | Values | Description |
| --- | --- | --- |
| `ETHx_MAC` / `ETHERNETx_MAC` | MAC address, e.g. `02:00:00:00:00:01` | Identifies the physical NIC. A MAC match is required for role and IP configuration. Virtual interfaces, such as VLANs and bridges, are skipped during matching, and their existing assignments are left unchanged even if they use the same MAC. A `config.xml` with a duplicated interface role rejects the update. Without `WAN_IF`/`LAN_IF`, a MAC given twice logs a warning and the NIC with the lower index wins; an empty or malformed MAC does not match any NIC. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `wan`, `lan` | The first matching NIC to request a free role in `ifconfig -l` order gets it. If the role is already taken, pfcontext assigns an OPT role automatically. Existing WAN or LAN assignments outside the context keep their roles. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `opt1`, `opt2`, … | Values `opt1`–`opt9999`. A requested role is reserved: NICs without a request do not take it. If it is already taken (another NIC asked first, or an assignment outside the context uses it), pfcontext assigns an OPT role automatically. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Empty or omitted | Keeps the NIC’s existing WAN or LAN role if no matched NIC explicitly requests it. In all other cases, pfcontext assigns an OPT role automatically (see below). |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Unrecognized value, e.g. `other`, `opt0`, `opt08` | Logs a warning and assigns an OPT role automatically. |
| `ETHx_IP` / `ETHERNETx_IP` | Static IPv4 address, e.g. `192.0.2.10` | Set `IP` and `MASK` together to add a NIC assignment or move a role to another NIC. Strict format: four decimal octets without leading zeros; `0.0.0.0` and `255.255.255.255` are rejected. If only one of the two is set, or a value is invalid, the whole update is refused (`PERMANENT`, `invalid_interface_ip`/`invalid_interface_mask`) before any NIC is changed. If both are omitted, pfcontext keeps the existing configuration for the selected role, if present. **Changing `TYPE` alone can remove the old managed assignment without creating a new one.** |
| `ETHx_MASK` / `ETHERNETx_MASK` | Dotted IPv4 netmask, e.g. `255.255.255.0` | Set together with `IP`. For a `/24` network, enter `255.255.255.0`. Only a contiguous mask from `/1` to `/32` is accepted; a prefix such as `/24` is not. |
| `ETHx_GATEWAY` / `ETHERNETx_GATEWAY` | IPv4 address, e.g. `192.0.2.1` | Sets the default gateway for the WAN role only; on a NIC with another role it is ignored. If a gateway is wanted but there is not exactly one `wan` role, the update is refused. In the early step (`--early`) the gateway must be inside the WAN subnet, otherwise nothing is written. See `WAN_GATEWAY` under **System** for the fallback. |
| `ETHx_DNS` / `ETHERNETx_DNS` | Space-separated IPv4 or IPv6 addresses | **Replaces** the system DNS list (`//system/dnsserver`) with the servers from the context, regardless of whether the MAC matches a NIC; if the context has none, the list is not touched. The NIC of `WAN_IF` goes first, or the `TYPE=wan` one when `WAN_IF` is unset or ignored; the other indexes follow in numeric order. pfcontext removes duplicates and uses up to four servers by default (the limit cannot be changed from `context.sh`). Loopback, `0.0.0.0/8`, multicast, `::`, `::1`, `fe80::/10` and `ff00::/8` addresses and any invalid token refuse the update (`PERMANENT`, `invalid_dns_server`). |

**`WAN_IF` / `LAN_IF` (0.4.45)** choose the NIC of the `wan` and `lan` roles instead of `ETHx_TYPE`: `WAN_IF="ETH2"` gives `wan` to the NIC whose MAC is `ETH2_MAC` (or `ETHERNET2_MAC`). Values are exactly `ETH0`–`ETH50` in upper case, with no blanks, quotes or leading zeros (strict since 0.5.03). Both are optional and have **no default**: without them `TYPE` works as before. When set, they are checked before any change:

- **A wrong variable is ignored and the other one is applied (0.5.03):** a value outside `ETH0`–`ETH50` (also an empty one, lower case or with a blank), a missing or malformed `ETHx_MAC`, or a MAC also declared for another index makes only that variable void; an `ERROR ... ignored (invalid_wan_if)` line is logged and that role follows `TYPE` or `config.xml` as if the variable were unset. The role is then assigned as if the variable were unset: by `ETHx_TYPE`, by the NIC (MAC or name) that `config.xml` already binds to it, or else as an `optN`. An image prepared with `pfcontext-golden-image` keeps `<if>` of `wan` and `lan`, so such a NIC still gets its role and the address of its `ETHx_IP`/`ETHx_MASK`/`ETHx_GATEWAY` even though its variable was wrong.
- **A conflict is refused whole (0.5.03):** if the valid variable takes the NIC that still holds the other role in `config.xml` and that role has no other NIC (for example `WAN_IF=ETH1` while `LAN_IF` is wrong and the LAN sits on `ETH1`), no network assignment is changed (`ignored_lan_if_conflict`; also `role_nic_conflict` when two roles would share one NIC) and both roles stay. A different `PASSWORD` of the context can still be set by the boot service in that case, as with any other network error.
- The same NIC for both roles rejects the update.
- A NIC that is not present yet is retried later. A role held by an entry pfcontext does not manage (VLAN, bridge) is not taken over.
- A `TYPE` that contradicts them is ignored with a warning: any `TYPE` on the selected NIC, or a `wan`/`lan` `TYPE` on another NIC.
- A role moves to another NIC only if that NIC has `IP` and `MASK`, or if `config.xml` already binds the role to it. The `ETHx_DNS` of the `WAN_IF` NIC come first.

*Migration:* existing `TYPE` settings keep working, also together with `WAN_IF`/`LAN_IF`. To move over, add `WAN_IF`/`LAN_IF` that point at the same NICs, then remove the `wan`/`lan` `TYPE` lines; `TYPE` stays valid for `optN`. Removing the `wan`/`lan` `TYPE` is not planned before the first stable release. *Limit:* if a WAN or LAN NIC is replaced while the VM is off and `WAN_IF`/`LAN_IF` change at the same time, the boot can stop at the interface assignment prompt, as it already can when a WAN or LAN NIC is replaced without them.

NICs are matched to `ETHx_MAC` by the permanent hardware address (`hwaddr`), or by the current address when none is shown; an active address that differs from it (an inherited `spoofmac`) is set to it.

**Automatic OPT roles** are bound to the NIC MAC address saved in `config.xml`: a NIC keeps its `optN` when other NICs are added, removed or renamed. Removing a NIC leaves its number free; a new NIC gets the lowest free number. An explicit `TYPE` takes priority.

Do not give two NICs addresses in overlapping subnets: routing becomes ambiguous and access can be lost. pfcontext logs a warning. While pfSense boots, event-triggered runs are queued and the boot service applies the context after the interfaces are set up.

Before pfSense checks interfaces at boot, an early script updates device names in `config.xml` by hardware MAC. It also removes the `optN` assignment of a NIC removed while the VM was off, if the assignment still has its default description (`OPTn`) and its MAC is neither present nor listed in the context. Other interface settings of that assignment are lost; firewall rules, bridge members and other references to it remain and apply to the NIC that takes the number later. A copy of the previous `config.xml` is kept in `/cf/conf/backup/`. pfSense may still ask for interface assignment on the console if WAN or LAN lost its NIC, the context cannot be read, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.

**Early network context (0.5.02):** right after that script, `ContextOnly --early` plans the network from the context and writes only `config.xml`: the `wan`/`lan`/`optN` roles and their addresses, the WAN gateway (`WANGW`, `defaultgw4`), DNS servers, the host name and the firewall blocks of the WAN. It changes nothing live (no `ifconfig`, route, password, services, queue or first-boot marker); pfSense then applies the addresses from `config.xml` while it starts, so the first console menu already shows the context addresses and no run has to change an address that carries the default route. It does nothing without the context CD-ROM, with an invalid network context, or while another run or a package transaction is active; the boot service then applies the context as before. The password, SSH keys, `SSH_ENABLE` and the rest are still applied by the normal run (the boot service, the queue or a manual run), which finds the network unchanged. A template prepared with `pfcontext-golden-image --all` carries no addresses, routes, gateways or DNS servers, so a clone starts without any ("None") until the context is applied. This does not cover a later change of the WAN subnet on a running VM (see the known limitations).

### System

| Variable | Values | Behaviour |
| --- | --- | --- |
| `SET_HOSTNAME` | letters, digits, `-`, `.`; at most 253 characters | Sets the system hostname (in `config.xml` also in the early step). No leading or trailing `.` or `-`, no `..`, `.-` or `-.`, no blanks or quotes; the length of one label is not checked. An invalid value refuses the update (`PERMANENT`, `invalid_hostname`): `config.xml` is not synchronised. |
| `WAN_GATEWAY` | IPv4 address | Used only when the WAN interface has no `GATEWAY`. A non-empty value must be a valid IPv4 address even when `ETHx_GATEWAY` is set: an invalid one refuses the whole update (`PERMANENT`, `invalid_wan_gateway`). |
| `PASSWORD` | up to 72 bytes | `admin` password (plain text only: `USERNAME`, `PASSWORD_BASE64` and `CRYPTED_PASSWORD*` are ignored), applied in every normal run (boot, event or queue, manual), not in the early step; empty or unset: not changed, the same password: not written. More than 72 bytes refuses the run (`PERMANENT`, `password_too_long`). The password is written even if a network step failed earlier and is never rolled back. |
| `PASSWORD_ROOT` | up to 72 bytes | Sets the `admin` password too (not the `root` user) and overrides `PASSWORD` when it is non-empty; an empty value falls back to `PASSWORD`, a value that is too long is not replaced by `PASSWORD`. |
| `SSH_PUBLIC_KEY` | one OpenSSH key per line | Keys are only **added** to `config.xml` and `authorized_keys`; nothing is removed. A key deleted in the WebGUI returns while it stays here. One invalid or conflicting line refuses the whole key update (`PERMANENT`, `ssh_key_invalid`/`ssh_key_conflict`), and `SSH_ENABLE` and the first-boot block are skipped; network and password changes made earlier in the same run stay. Blank lines and `#` comments are ignored. Applied in every normal run, not in the early step. A key does not enable SSH. Unlike OpenNebula, removing a key from the context does not revoke it in pfSense, and `SSH_PUBLIC_KEY_EXCLUSIVE` and `USERNAME` are not used. |

### Firewall and services

| Variable | Values | Default | Behaviour |
| --- | --- | --- | --- |
| `SSH_ENABLE` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `YES` sets `system/ssh/enable` in `config.xml`, reloads `sshd` and the packet filter; `NO` removes the flag and asks the listener to stop (the code does not touch established sessions). It does not edit any firewall rule and does not open port 22 on WAN by itself: the pfSense rules apply (a reload of the filter can refresh the automatic rules of pfSense). Unset or empty: SSH is not touched. Whitespace and quotes are removed from the whole value before the comparison (only blanks or quotes count as empty); other values only log a warning. Applied in every normal run (boot, event or queue, manual), not in the early step. Skipped, `NO` too, when an earlier step of the same run set an error flag (password, XML or context error); an ignored `WAN_IF`/`LAN_IF` sets none. If `config.xml` and the running `sshd` already match, nothing is written or restarted (`UNCHANGED`). A failed apply is `TRANSIENT` (`sshd_apply_failed`), the queue retries it and earlier changes are not rolled back; `CHANGED` in the log means the pfSense script reported success, not a successful login. |
| `PFCTL` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `NO` **disables** `pf` and keeps it disabled; `YES` enables it. **Unset or empty: `pf` is not touched** (since 0.4.29; earlier versions disabled it). Other values change nothing (blanks and quotes are not removed: `"NO "` is not `NO`). An earlier `NO` stays in effect until `YES` or a reboot. Applied in every normal run, not in the early step; skipped after an earlier error of the same run. This switch is the pf kernel state; `BLOCK_*` below are WAN flags in `config.xml`. |
| `BLOCK_PRIVATE_NETWORKS` | `YES`, `NO` (exactly, upper case) | `YES` | `YES` blocks private networks on WAN (an empty value is `YES` too). Any other value refuses the update (`PERMANENT`, `invalid_block_private_networks`). Also written in the early step. Without a `wan` role: warning, skipped. |
| `BLOCK_BOGON_NETWORKS` | `YES`, `NO` (exactly, upper case) | `YES` | `YES` blocks bogon networks on WAN (an empty value is `YES` too). Any other value refuses the update (`PERMANENT`, `invalid_block_bogon_networks`). Also written in the early step. Without a `wan` role: warning, skipped. |
| `RC_RELOAD_IFACE` | `YES`, `NO` | `NO` | Only the exact `YES` forces `restartallwan`; any other value is `NO` without a warning, and `NO` does not stop the automatic restart when interfaces change. Applied in every normal run, not in the early step. |
| `RC_RELOAD_ALL` | `YES`, `NO` | `NO` | Only the exact `YES` runs `rc.reload_all` and then `restartallwan`; it replaces `RC_RELOAD_IFACE`. Applied in every normal run, not in the early step. |
| `FIRST_BOOT` | `YES`, `NO` | `NO` | Reserved: forces the first-boot block, which currently performs no extra actions. Only the exact `YES` counts; the first-boot marker is written on the first normal run whatever the value. |

**Web GUI certificate and SSH host keys:** pfcontext remembers both when it is installed and replaces them once after the next boot, so VMs deployed from one image do not share private keys. Prepare the template with `pfcontext-golden-image --all` after installing the package (it checks that the template was not rebooted, replaces the `admin` password with an unstored random one unless `--keep-admin-password` is given, empties the logs, deletes the configuration backups with `--clean-backups`, and powers off), without a reboot in between. A certificate that is not the pfSense `GUI default` one and host keys changed after the installation are kept; SSH clients will report the new host key. Steps: [golden image](pfSense/INSTALL.md#golden-image-vm-template), [keeping them on one VM](pfSense/INSTALL.md#keep-the-current-certificate-and-ssh-host-keys-one-time).

**LAN DHCP:** on a fresh installation pfcontext once removes the installer defaults: the DHCP server with pool `192.168.1.100`–`192.168.1.199`, and the DHCPv6 server with pool `::1000`–`::2000` together with its router advertisements. Other settings are kept. After that DHCP is yours to configure.

Disk: the root GPT ZFS/UFS partition is expanded automatically; no variables are required and none is read (`GROW_ROOTFS="NO"` and `GROW_FS` do not switch it off). Each run checks the actual disk; for ZFS it also runs `zpool online -e`, which is safe to repeat. Unfinished or failed work is retried by the queue service.

### All OpenNebula context variables

Checked against the OpenNebula 7.4 documentation on 2026-12-05. The table lists every variable of the `CONTEXT` section of the OpenNebula VM template ([template reference](https://docs.opennebula.io/7.4/product/operation_references/configuration_references/template/#context-section)), the guest contextualization pages ([Linux](https://github.com/OpenNebula/one-apps/wiki/linux_feature), [Windows](https://github.com/OpenNebula/one-apps/wiki/win_feature)) and the fields that OpenNebula itself generates (OneGate, virtual router, devices), with its meaning in OpenNebula and what `pfcontext` does with it. **Supported** means applied as described in the tables above; **Partly** has the limit given in the last column; **Ignored** means that the variable is not read at all. Every name that is not in this document or in the tables above is **ignored without a warning or an error** (the run still ends with code 0), even when OpenNebula generates it or the Sunstone wizard offers it. A name exported by `context.sh` stays in the environment of the child processes of that run.

| Variable | Meaning in OpenNebula | pfcontext | Note |
| --- | --- | --- | --- |
| **General and network generation** | | | |
| `NETWORK` | `YES` makes OpenNebula generate the `ETHx_*` values for the NICs. | Ignored | A setting of the template; the guest never reads it, and `NETWORK="NO"` does not switch pfcontext off. |
| `NETCFG_TYPE` | Network configuration service of a Linux/BSD guest (`bsd`, `interfaces`, `netplan`, `networkd`, `nm`, `scripts`; empty: detect). | Ignored | pfSense configures its own interfaces. |
| `NETCFG_NETPLAN_RENDERER` | Netplan renderer (`networkd` or `NetworkManager`), Linux only. | Ignored | Not applicable. |
| `SET_HOSTNAME` | Host name of the VM. | Supported | See **System** above. |
| `DNS_HOSTNAME` | `YES`: host name from the reverse DNS name of the first IP. | Ignored | Use `SET_HOSTNAME`. |
| `DNS` | DNS server of the VM (global). | Ignored | Use `ETHx_DNS`. |
| `VARIABLE` | An arbitrary variable of the template (the name is yours; `$NIC[...]`, `$NETWORK[...]`, `$IMAGE[...]`, `$USER[...]` are expanded by OpenNebula before the ISO is made). | Ignored | Read only if the final name is one of the pfcontext variables of this document. |
| **Network interface `ETHx_*` (x = 0, 1, …)** | | | |
| `ETHx_MAC` | Finds the interface (MAC address). | Supported | Physical NIC only; see **Network interfaces** above. |
| `ETHx_IP` | IPv4 address of the interface. | Supported | Static, together with `ETHx_MASK`. |
| `ETHx_MASK` | Network mask. | Supported | Contiguous mask in dotted decimal. |
| `ETHx_GATEWAY` | Default IPv4 gateway of the interface. | Partly | Applied to the WAN role only; ignored on other roles. |
| `ETHx_DNS` | DNS servers of the network. | Partly | Merged into one system DNS list (IPv4 and IPv6, at most 4); not per interface. |
| `ETHx_METHOD` | IPv4 method: empty or `static`, `dhcp`, `skip`. | Ignored | `dhcp` is not started; a valid `IP` and `MASK` are applied even if the method says `skip`. |
| `ETHx_NETWORK` | Network address. | Ignored | The mask is not derived from it. |
| `ETHx_IP6`, `ETHx_IPV6` | IPv6 address (`IPV6` is the legacy name). | Ignored | IPv6 addresses are not applied. |
| `ETHx_IP6_PREFIX_LENGTH` | IPv6 prefix length. | Ignored | Not applied. |
| `ETHx_IP6_ULA`, `ETHx_IP6_GLOBAL` | IPv6 unique local address / global address generated by OpenNebula. | Ignored | Not applied. |
| `ETHx_IP6_METRIC` | Metric of the IPv6 default route (Linux). | Ignored | Not applied. |
| `ETHx_IP6_METHOD` | IPv6 method: `static`, `auto`, `dhcp`, `disable`, `skip`. | Ignored | SLAAC and DHCPv6 are not started. |
| `ETHx_GATEWAY6`, `ETHx_IP6_GATEWAY` | Default IPv6 gateway (the second name is what OpenNebula generates). | Ignored | Not applied. |
| `ETHx_ROUTES` | Custom routes: `<network> via <gateway>`, comma-separated. | Ignored | No routes are created. |
| `ETHx_MTU` | MTU of the interface. | Ignored | The MTU is not changed. |
| `ETHx_METRIC` | Metric of the IPv4 default route. | Ignored | Not applied. |
| `ETHx_SEARCH_DOMAIN` | DNS search domain from the NIC, address range or virtual network. | Ignored | Not applied. |
| `ETHx_VLAN_ID` | VLAN ID of the NIC or network. | Ignored | No VLAN is created. |
| `ETHx_EXTERNAL` | Marks an external NIC. | Ignored | Not used. |
| `ETHx_CONTEXT_FORCE_IPV4` | Forces the IPv4 context on an IPv6 or dual-stack network. | Ignored | Not used. |
| `ETHx_VROUTER_IP`, `ETHx_VROUTER_IP6`, `ETHx_VROUTER_IP6_GLOBAL`, `ETHx_VROUTER_MANAGEMENT` | Floating IPv4/IPv6 address and management flag of a virtual router. | Ignored | Not used. |
| `ETHx_ALIASy_MAC`, `_IP`, `_MASK`, `_NETWORK` | MAC, IPv4 address, mask and network of the alias y of NIC x. | Ignored | No alias address is created. The MAC is still found in `context.sh` by `iface-remap.sh` (see **Trust** below). |
| `ETHx_ALIASy_IP6`, `_IPV6`, `_IP6_ULA`, `_IP6_PREFIX_LENGTH`, `_IP6_METHOD`, `_IP6_METRIC` | IPv6 address (legacy name), ULA, prefix length, method and metric of the alias. | Ignored | Not applied. |
| `ETHx_ALIASy_GATEWAY`, `_GATEWAY6`, `_MTU`, `_METHOD`, `_METRIC`, `_DNS` | Gateway, IPv6 gateway, MTU, method, metric and DNS of the alias (the documentation marks them as not supported for the alias). | Ignored | Not applied. |
| `ETHx_ALIASy_IP6_GATEWAY`, `_ROUTES`, `_SEARCH_DOMAIN`, `_VLAN_ID`, `_EXTERNAL`, `_CONTEXT_FORCE_IPV4`, `_VROUTER_*` | Further fields that OpenNebula generates for an alias (not in the template reference). | Ignored | Not applied. |
| **Users, passwords, SSH** | | | |
| `USERNAME` | User created or changed by the credentials below (Linux; default `root`). | Ignored | Only the existing `admin` user is set. |
| `PASSWORD` | Plain password of `USERNAME`. | Partly | Sets the `admin` password only (up to 72 bytes); see **System** above. |
| `PASSWORD_BASE64` | Base64 password. | Ignored | Use `PASSWORD`. A clone of a prepared image has a random password, so this leaves only `SSH_PUBLIC_KEY` or the console. |
| `CRYPTED_PASSWORD`, `CRYPTED_PASSWORD_BASE64` | Password hash (Linux), plain or Base64. | Ignored | Use `PASSWORD`. |
| `SSH_PUBLIC_KEY` | Public keys of `USERNAME`/`root`, one per line; OpenNebula 7.4 keeps them in a managed block and removes keys that left the context. | Partly | Keys are only added, to the `admin` user in `config.xml` and to `/root/.ssh/authorized_keys`; a removed key stays. Does not enable SSH (see `SSH_ENABLE`). |
| `SSH_PUBLIC_KEY_EXCLUSIVE` | `YES`: the context is the only source of keys (Linux). | Ignored | Keys are never removed. |
| `ENABLE_SSH` | `NO` disables the automatic start of `sshd` (Windows). | Ignored | Use `SSH_ENABLE`. |
| `WINADMIN` | `NO`: treat the Windows user as a standard user (Windows). | Ignored | Not applicable. |
| `SECURETTY` | PAM `securetty` check (Linux). | Ignored | Not applicable. |
| **Scripts, files, cloud-init** | | | |
| `START_SCRIPT`, `START_SCRIPT_BASE64` | Script run at boot, plain or Base64. | Ignored | Not run. |
| `INIT_SCRIPTS` | List and order of the ISO scripts (default `init.sh`). | Ignored | Not run. |
| `FILES`, `FILES_DS` | Files or File images added to the context ISO. | Ignored | Not copied and not run. |
| `USER_DATA`, `USERDATA`, `USER_DATA_ENCODING` | cloud-config data, its compatibility alias and the encoding (Linux). | Ignored | Not read. |
| `TARGET`, `DEV_PREFIX` | Device and device prefix of the context ISO. | Ignored | The ISO is expected on `/dev/cd0`. |
| **Guest options** | | | |
| `TIMEZONE` | Time zone (zoneinfo name on Linux, `tzutil` name on Windows). | Ignored | Not set. |
| `GROW_ROOTFS`, `GROW_FS` | Disable the growing of the root file system / list of extra mount points or drives to grow. | Ignored | The root GPT ZFS/UFS partition is always expanded (see **Disk** above); `GROW_ROOTFS="NO"` does not stop it. |
| `IGNORE_SWAP`, `RECREATE_RUN` | Skip swap auto-mounting / restore `/run` (Linux). | Ignored | Not applicable. |
| `EJECT_CDROM` | Eject the context CD when done (Windows). | Ignored | The CD is not ejected. |
| **OneGate** | | | |
| `TOKEN`, `ONEGATE_ENDPOINT` | `YES` creates `token.txt` / OneGate API address (added automatically with `TOKEN=YES`). | Ignored | `token.txt` is not read. |
| `REPORT_READY` | Send `READY=YES` to OneGate. | Ignored | No ready signal is sent. |
| `READY_SCRIPT`, `READY_SCRIPT_PATH` | Script (inline or in the guest) that must succeed before `READY=YES` is sent (Linux). | Ignored | Not run. |
| `RETRY_COUNT`, `RETRY_INTERVAL` | Number of `REPORT_READY` attempts and the pause in seconds (Linux). | Ignored | Not used. |
| `VMID`, `DISK_ID` | ID of the VM / of the context disk, generated by OpenNebula. | Ignored | Not used. |
| **Virtual router and devices (generated by OpenNebula)** | | | |
| `VROUTER_ID`, `VROUTER_KEEPALIVED_ID`, `VROUTER_KEEPALIVED_PASSWORD` | Virtual router ID, VRRP ID (1–255) and keepalived password. | Ignored | Not used. |
| `DISKx_MOUNT_TAG`, `DISKx_MOUNT_POINT` | Tag and mount point of a file-system volume. | Ignored | Not mounted. |
| `PCIx_ADDRESS` and the other `PCIx_*` | Guest PCI address and parameters of a PCI NIC. | Ignored | Not used. |

`pfcontext` has its own variables that OpenNebula does not define: `WAN_IF`, `LAN_IF`, `ETHx_TYPE` / `ETHERNETx_TYPE`, `WAN_GATEWAY`, `PASSWORD_ROOT`, `SSH_ENABLE`, `PFCTL`, `BLOCK_PRIVATE_NETWORKS`, `BLOCK_BOGON_NETWORKS`, `RC_RELOAD_IFACE`, `RC_RELOAD_ALL`, `FIRST_BOOT`; the `ETHERNETx_*` names (`MAC`, `IP`, `MASK`, `GATEWAY`, `DNS`) are accepted as aliases of `ETHx_*`. They are described in the tables above. Names that appear only in some contextualization packages or in other products and are not in the template reference, such as `HOSTNAME` (the old name of `SET_HOSTNAME`), the global `SEARCH_DOMAIN`, `GATEWAY_IFACE`, `RDP_PORT` and `RDP_SECURITY` (used by Sunstone remote access), `ZONE` or `ZONE_ID`, are ignored too.

**MAC addresses in the context:** at boot `iface-remap.sh` reads `context.sh` as text and takes every MAC-like string in it, whatever the variable is called (also an ignored one such as `ETHx_ALIASy_MAC`). An `optN` assignment with the default description whose MAC is on no NIC is removed only if that MAC is nowhere in the context; a MAC that stays in the context, even in an ignored variable, keeps the assignment.

**Trust:** `context.sh` is run (`.`) as root in the shell of `ContextOnly` with `set -a`, and the status of that command is not checked. A fixed list of the variables of pfcontext itself is saved before and restored after, so the context cannot override them by accident; this is not a sandbox, and functions, traps or other variables of the file are not isolated. Use only the ISO that OpenNebula generated and do not put unused secrets into the context. If a regular file `/mnt/context/context.sh` already exists, a normal run reads it even when the mount of the CD-ROM failed (by the code; not observed on a stand).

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
