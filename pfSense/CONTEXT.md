# pfcontext — context variables

Reference of the `context.sh` variables that pfcontext reads. Only the variables described here are read; any other name in `context.sh` has no effect. Installation and golden image: [INSTALL.md](INSTALL.md). Overview: [README](../README.md).

## Contents

1. [How the context is read](#1-how-the-context-is-read)
2. [Example](#2-example)
3. [Network interfaces](#3-network-interfaces)
4. [System](#4-system)
5. [Firewall and services](#5-firewall-and-services)
6. [Behaviour without variables](#6-behaviour-without-variables)
7. [Trust](#7-trust)

## 1. How the context is read

`context.sh` is read from the OpenNebula virtual CD-ROM: device `/dev/cd0`, label `CONTEXT`. The `devd` rule reacts to `iso9660/CONTEXT`; an ISO on another device (for example `/dev/cd1`) is not read.

| Step | When | What it applies |
| --- | --- | --- |
| **Early** (`ContextOnly --early`) | Before pfSense configures the interfaces | Writes `config.xml` only: roles, addresses, WAN gateway, DNS servers, host name, WAN blocks. Nothing live. |
| **Normal** (boot service, `devd` events, queue, manual `/etc/context.d/ContextOnly`) | After the interfaces are set up | The rest: password, SSH keys, `SSH_ENABLE`, `PFCTL`, reloads, disk expansion. The network is already in place if the early step succeeded. |

"Not in the early step" below means the variable is applied only by the normal run.

## 2. Example

The template example is in the [README](../README.md#quick-start). With `NETWORK="YES"` OpenNebula generates the `ETHx_*` values of every NIC; pfcontext uses `ETHx_MAC`, `ETHx_IP`, `ETHx_MASK`, `ETHx_GATEWAY` and `ETHx_DNS`. The roles (`WAN_IF`, `LAN_IF`) are added by hand.

## 3. Network interfaces

`x` is the NIC index in `context.sh` (`0`, `1`, …); use the same index for all settings of one NIC. A non-empty `ETHx_*` value takes precedence over `ETHERNETx_*`. `TYPE` values are case-insensitive.

### 3.1 Per-NIC variables

| Variable | Values | Description |
| --- | --- | --- |
| `ETHx_MAC` / `ETHERNETx_MAC` | MAC address, e.g. `02:00:00:00:00:01` | Identifies the physical NIC; a match is required for role and IP configuration. Virtual interfaces (VLAN, bridge) are skipped in matching and their assignments stay unchanged, also with the same MAC. A `config.xml` with a duplicated interface role rejects the update. Without `WAN_IF`/`LAN_IF`, a MAC given twice logs a warning and the NIC with the lower index wins; an empty or malformed MAC matches no NIC. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `wan`, `lan` | The first matching NIC (in `ifconfig -l` order) that requests a free role gets it; if the role is taken, the NIC gets an OPT role. WAN and LAN assignments outside the context keep their roles. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | `opt1`–`opt9999` | The requested role is reserved: NICs without a request do not take it. If it is already taken (another NIC asked first, or an assignment outside the context uses it), the NIC gets an OPT role. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Empty or omitted | Keeps the existing WAN or LAN role of the NIC if no matched NIC explicitly requests it; otherwise the NIC gets an OPT role. |
| `ETHx_TYPE` / `ETHERNETx_TYPE` | Other value, e.g. `other`, `opt0`, `opt08` | Logs a warning; the NIC gets an OPT role. |
| `ETHx_IP` / `ETHERNETx_IP` | IPv4 address, e.g. `192.0.2.10` | Set `IP` and `MASK` together to add a NIC assignment or move a role to another NIC. Four decimal octets without leading zeros; `0.0.0.0` and `255.255.255.255` are rejected. If only one of the two is set, or a value is invalid, the whole update is refused before any NIC is changed (`PERMANENT`, `invalid_interface_ip`/`invalid_interface_mask`). If both are omitted, the existing configuration of the selected role is kept. **Changing `TYPE` alone can remove the old managed assignment without creating a new one.** |
| `ETHx_MASK` / `ETHERNETx_MASK` | Dotted netmask, e.g. `255.255.255.0` | Set together with `IP`. Only a contiguous mask from `/1` to `/32`; a prefix such as `/24` is not accepted. |
| `ETHx_GATEWAY` / `ETHERNETx_GATEWAY` | IPv4 address, e.g. `192.0.2.1` | Default gateway of the WAN role; ignored on a NIC with another role. If a gateway is set and there is not exactly one `wan` role, the update is refused. In the early step the gateway must be inside the WAN subnet, otherwise nothing is written. Fallback: `WAN_GATEWAY` (section 4). |
| `ETHx_DNS` / `ETHERNETx_DNS` | Space-separated IPv4 or IPv6 addresses | **Replaces** the system DNS list (`//system/dnsserver`), whether or not the MAC matches a NIC; if the context has none, the list is not touched. The `WAN_IF` NIC goes first (or the `TYPE=wan` one when `WAN_IF` is unset or ignored), the other indexes follow in numeric order. Duplicates are removed; at most four servers (the limit cannot be set from `context.sh`). Loopback, `0.0.0.0/8`, multicast, `::`, `::1`, `fe80::/10`, `ff00::/8` and any invalid token refuse the update (`PERMANENT`, `invalid_dns_server`). |
| `WAN_IF` | `ETH0`–`ETH50` (upper case) | Optional, no default. Gives the `wan` role to the NIC whose MAC is `ETHx_MAC` of that index, instead of `ETHx_TYPE=wan`. A wrong value is ignored. See [3.2](#32-wan_if-and-lan_if). |
| `LAN_IF` | `ETH0`–`ETH50` (upper case) | Optional, no default. Gives the `lan` role to the NIC whose MAC is `ETHx_MAC` of that index, instead of `ETHx_TYPE=lan`. A wrong value is ignored. See [3.2](#32-wan_if-and-lan_if). |

### 3.2 `WAN_IF` and `LAN_IF`

`WAN_IF` and `LAN_IF` choose the NIC of the `wan` and `lan` roles instead of `ETHx_TYPE`: `WAN_IF="ETH2"` gives `wan` to the NIC whose MAC is `ETH2_MAC` (or `ETHERNET2_MAC`). The value is exactly `ETH0`–`ETH50` in upper case, without blanks, quotes or leading zeros. Both are optional and have **no default**: without them `TYPE` applies. They are checked before any change:

- **A wrong variable is ignored and the other one is applied.** A value outside `ETH0`–`ETH50` (also empty, lower case or with a blank), a missing or malformed `ETHx_MAC`, or a MAC also declared for another index voids only that variable. An `ERROR ... ignored (invalid_wan_if)` line is logged and the role is assigned as if the variable were unset: by `ETHx_TYPE`, by the NIC (MAC or name) that `config.xml` already binds to it, or as an `optN`. An image prepared with `pfcontext-golden-image` keeps `<if>` of `wan` and `lan`, so such a NIC still gets its role and the address of its `ETHx_IP`/`ETHx_MASK`/`ETHx_GATEWAY`.
- **A conflict is refused whole.** If the valid variable takes the NIC that still holds the other role in `config.xml` and that role has no other NIC (for example `WAN_IF=ETH1` while `LAN_IF` is wrong and the LAN sits on `ETH1`), no network assignment is changed (`ignored_lan_if_conflict`; `role_nic_conflict` when two roles would share one NIC) and both roles stay. A different `PASSWORD` of the context is still set by the boot service, as after any other network error.
- The same NIC for both roles rejects the update.
- A NIC that is not present yet is retried later. A role held by an entry pfcontext does not manage (VLAN, bridge) is not taken over.
- A `TYPE` that contradicts them is ignored with a warning: any `TYPE` on the selected NIC, or a `wan`/`lan` `TYPE` on another NIC.
- A role moves to another NIC only if that NIC has `IP` and `MASK`, or if `config.xml` already binds the role to it.

**Migration.** Existing `TYPE` settings keep working, also together with `WAN_IF`/`LAN_IF`. To move over, add `WAN_IF`/`LAN_IF` that point at the same NICs and remove the `wan`/`lan` `TYPE` lines; `TYPE` stays valid for `optN`. **Limit.** If a WAN or LAN NIC is replaced while the VM is off and `WAN_IF`/`LAN_IF` change at the same time, the boot can stop at the interface assignment prompt, as it can when a NIC is replaced without them.

### 3.3 Matching NICs and `optN` roles

NICs are matched to `ETHx_MAC` by the permanent hardware address (`hwaddr`), or by the current address when none is shown; an active address that differs from it (an inherited `spoofmac`) is set to it.

Automatic `optN` roles are bound to the NIC MAC saved in `config.xml`: a NIC keeps its `optN` when other NICs are added, removed or renamed. Removing a NIC leaves its number free; a new NIC gets the lowest free number. An explicit `TYPE` takes priority.

**Two NICs with addresses in overlapping subnets make routing ambiguous and access can be lost.** pfcontext logs a warning. While pfSense boots, event-triggered runs are queued and the boot service applies the context after the interfaces are set up.

### 3.4 Boot-time handling

Before pfSense checks the interfaces at boot, an early script corrects device names in `config.xml` by hardware MAC. It also removes the `optN` assignment of a NIC removed while the VM was off, if the assignment has its default description (`OPTn`) and its MAC is neither present nor listed in the context. Other settings of that assignment are lost; firewall rules, bridge members and other references to it remain and apply to the NIC that takes the number later. The previous `config.xml` is kept in `/cf/conf/backup/`. With `PF_CONTEXT=NO`, an invalid `PF_CONTEXT` or a context CD-ROM that cannot be read the script changes nothing; without a context CD-ROM (also an empty drive) it still corrects device names. pfSense can still ask for interface assignment on the console if WAN or LAN lost its NIC, the context cannot be read, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.

**Early network context.** Right after that script, `ContextOnly --early` writes to `config.xml` only: the `wan`/`lan`/`optN` roles and their addresses, the WAN gateway (`WANGW`, `defaultgw4`), DNS servers, the host name and the WAN blocks. It changes nothing live (no `ifconfig`, route, password, services, queue or first-boot marker). pfSense applies the addresses from `config.xml` while it starts, so the first console menu shows the context addresses. The step does nothing without the context CD-ROM, with an invalid network context, or while another run or a package transaction is active; the boot service then applies the context. The password, SSH keys, `SSH_ENABLE` and the rest are applied by the normal run. A template prepared with `pfcontext-golden-image --all` has no addresses, routes, gateways or DNS servers, so a clone starts without any until the context is applied. A later change of the WAN subnet on a running VM is not covered by this step.

## 4. System

| Variable | Values | Behaviour |
| --- | --- | --- |
| `PF_CONTEXT` | `YES`, `NO` (case-insensitive, blanks around the value ignored; unlike `SSH_ENABLE` and `PFCTL`, `1` and `0` are not accepted) | Whether pfcontext applies the context at all. Unset, empty or `YES`: it is applied. `NO`: the context is ignored; the normal run, the early step, the boot-time repair of device names (3.4) and the `PFCTL=NO` watchdog change nothing (`config.xml`, roles, addresses, routes, gateway, DNS, host name, password, SSH keys, `SSH_ENABLE`, `PFCTL`); the current `pf`, SSH and WebGUI state stays as it is; the run logs one line and exits 0. Disk expansion (6.3), the one-time replacement of the WebGUI certificate and SSH host keys (6.1) and the DHCP cleanup (6.2) still run. Unfinished work is kept and applied by the next run with `YES` (a new CD-ROM or a manual run of `/etc/context.d/ContextOnly`), without a reboot. Any other value, `Enable` and `Disable` included: `ERROR`, nothing is applied, exit code 1, no retry (`PERMANENT`, `invalid_pf_context`). To read the value, pfcontext runs `context.sh` in a separate shell with an empty environment (no input, output discarded, at most 10 seconds) and takes the `PF_CONTEXT` it ends with, so the value is exactly what the shell sees, however it is written. `context.sh` is therefore run several times: once in each normal and early run before it is sourced (so twice per normal run), once by the boot-time repair of device names (3.4), every minute while the `PFCTL=NO` watchdog is active, and at most once per minute by the queue service while an interrupted run waits to be resumed. It should only assign variables: commands in it run every time, and a command it leaves in the background is stopped after the time limit; on pfSense such a command that is still running at the limit makes the value invalid. The value must not depend on the environment: the normal run checks it again after sourcing and applies nothing if it differs (`NO` or an invalid value there). A `context.sh` that does not run to its end (a syntax error, `exit`, `return`), ends with an error status or exceeds the time limit counts as an invalid value. A context CD-ROM that is present but cannot be read changes nothing and is retried later; without a context CD-ROM nothing changes compared with earlier versions. The boot-time script and the `PFCTL=NO` watchdog read the CD-ROM without mounting it and recognise a context disk by its `CONTEXT` volume label (`/dev/iso9660/CONTEXT`, as the `devd` rule); a readable `context.sh` counts also without the label. A CD-ROM whose `context.sh` cannot be read and that has no `CONTEXT` label counts as no context CD-ROM: an empty drive, another disc, but also a damaged context disc or one read before its label appears; the boot-time repair of device names and the watchdog then work as without a CD-ROM. Unlike `PFCTL`, which switches the packet filter on or off, `PF_CONTEXT` decides whether pfcontext applies anything, `PFCTL` included. |
| `PF_CONTEXT_LOG_LEVEL` | `OFF`, `ERROR`, `WARN`, `INFO` (default), `DEBUG` (case-insensitive, blanks around the value ignored) | Filters what pfcontext writes to `/var/log/context.log`: `OFF` writes nothing (except the unfiltered warning about the level file described below), `ERROR` only errors, `WARN` errors and warnings, `INFO` adds info records, `DEBUG` writes all records. Format, secret redaction, rotation, actions and exit codes do not change. Classified inside the same isolated run of `context.sh` as `PF_CONTEXT` (the raw value is never logged). `ContextOnly` (normal and `--early`) accepts and persists a valid value atomically to `/etc/context.d/loglevel` (mode `0644`) only after the post-source `PF_CONTEXT` check; all other pfcontext scripts read that regular file directly without caching, and `iface-remap.sh` applies the class from the context only to itself without writing the file. Unset, empty or `PF_CONTEXT=NO` removes `/etc/context.d/loglevel` and restores the default (`DEBUG` when `PFCTX_LOG_DEBUG=1`, otherwise `INFO`). An invalid value removes the file, logs one `WARN` without printing the value and uses `INFO` (even when `PFCTX_LOG_DEBUG=1`). An invalid `PF_CONTEXT` or an unreadable/absent context disk leaves the saved file and previous level unchanged. If saving or removing `/etc/context.d/loglevel` fails (including a non-regular target), one unfiltered `WARN` is written; that failure does not by itself change the exit code, and the in-process level still applies while other processes may continue using the old file. When no valid saved level exists at startup, `ContextOnly` holds its three startup `INFO` lines until acceptance, so a clean first boot with `OFF` keeps `/var/log/context.log` at zero bytes only if the log is clean, the early step reads the context and saves `OFF`, and no earlier diagnostics occurred; existing lines are never deleted and a level change takes effect from acceptance. Once `OFF` is accepted, it also hides errors, including later disk read failures and invalid `PF_CONTEXT` values: `/var/run/pfcontext.boot.state` describes only the boot service and `/var/run/pfcontext.events/` records deferred/failed queued runs, whereas with a saved `OFF` an ordinary failure of the early step (`--early`) to read the context leaves no line in the log; the boot service then reads the context itself. Emergency lines written directly when `modules/lock.sh` cannot be loaded are not filtered so a broken installation remains visible. `pfcontext-golden-image --all` and full package removal delete `/etc/context.d/loglevel`; if it cannot be removed or is not a regular file, `--all` stops with an error and package removal warns and leaves it. Package upgrades preserve it. |
| `SET_HOSTNAME` | letters, digits, `-`, `.`; at most 253 characters | Sets the host name (in `config.xml` also in the early step). No leading or trailing `.` or `-`, no `..`, `.-` or `-.`, no blanks or quotes; the length of one label is not checked. An invalid value refuses the update (`PERMANENT`, `invalid_hostname`) and `config.xml` is not synchronised. |
| `WAN_GATEWAY` | IPv4 address | Used only when the WAN interface has no `GATEWAY`. A non-empty value must be a valid IPv4 address even when `ETHx_GATEWAY` is set; an invalid one refuses the whole update (`PERMANENT`, `invalid_wan_gateway`). |
| `PASSWORD` | up to 72 bytes | `admin` password (plain text), applied in every normal run, not in the early step. Empty or unset: not changed; the same password: not written. More than 72 bytes refuses the run (`PERMANENT`, `password_too_long`). The password is written even if a network step failed earlier and is never rolled back. |
| `PASSWORD_ROOT` | up to 72 bytes | Also sets the `admin` password (not the `root` user) and overrides `PASSWORD` when non-empty; an empty value falls back to `PASSWORD`, a value that is too long is not replaced by `PASSWORD`. |
| `SSH_PUBLIC_KEY` | one OpenSSH key per line | Keys are only **added**, to the `admin` user in `config.xml` and to `/root/.ssh/authorized_keys`; nothing is removed, and a key deleted in the WebGUI returns while it stays here. One invalid or conflicting line refuses the whole key update (`PERMANENT`, `ssh_key_invalid`/`ssh_key_conflict`); `SSH_ENABLE` is then skipped, and network and password changes made earlier in the run stay. Blank lines and `#` comments are ignored. Applied in every normal run, not in the early step. A key does not enable SSH. |

## 5. Firewall and services

| Variable | Values | Default | Behaviour |
| --- | --- | --- | --- |
| `SSH_ENABLE` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `YES` sets `system/ssh/enable` in `config.xml`, reloads `sshd` and the packet filter; `NO` removes the flag and asks the listener to stop (established sessions are not touched). No firewall rule is edited and port 22 on WAN is not opened: the pfSense rules apply. Unset or empty: SSH is not touched. Whitespace and quotes are removed from the whole value before the comparison; other values only log a warning. Applied in every normal run, not in the early step. Skipped (`NO` too) when an earlier step of the same run set an error flag (password, XML or context error); an ignored `WAN_IF`/`LAN_IF` sets none. If `config.xml` and the running `sshd` already match, nothing is written or restarted (`UNCHANGED`). A failed apply is `TRANSIENT` (`sshd_apply_failed`); the queue retries it and earlier changes are not rolled back. `CHANGED` in the log means the pfSense script reported success, not a successful login. |
| `PFCTL` | `YES`/`1`, `NO`/`0` (case-insensitive) | not set | `NO` **disables** `pf` and keeps it disabled; `YES` enables it. **Unset or empty: `pf` is not touched.** Other values change nothing (blanks and quotes are not removed: `"NO "` is not `NO`). An earlier `NO` stays in effect until `YES` or a reboot. Applied in every normal run, not in the early step; skipped after an earlier error of the same run. It is the pf kernel state; `BLOCK_*` are WAN flags in `config.xml`. With `PF_CONTEXT=NO` (section 4) `PFCTL` is not read and an earlier `NO` is no longer kept: `pf` stays as it is until pfSense changes it, for example when it reloads the rules. |
| `BLOCK_PRIVATE_NETWORKS` | `YES`, `NO` (upper case only) | `YES` | `YES` blocks private networks on WAN (an empty value is `YES`). Any other value refuses the update (`PERMANENT`, `invalid_block_private_networks`). Also written in the early step. Without a `wan` role: warning, skipped. |
| `BLOCK_BOGON_NETWORKS` | `YES`, `NO` (upper case only) | `YES` | `YES` blocks bogon networks on WAN (an empty value is `YES`). Any other value refuses the update (`PERMANENT`, `invalid_block_bogon_networks`). Also written in the early step. Without a `wan` role: warning, skipped. |
| `RC_RELOAD_IFACE` | `YES`, `NO` | `NO` | Only the exact `YES` forces `restartallwan`; any other value is `NO` without a warning, and `NO` does not stop the automatic restart when interfaces change. Applied in every normal run, not in the early step. |
| `RC_RELOAD_ALL` | `YES`, `NO` | `NO` | Only the exact `YES` runs `rc.reload_all` and then `restartallwan`; it replaces `RC_RELOAD_IFACE`. Applied in every normal run, not in the early step. |

## 6. Behaviour without variables

### 6.1 Web GUI certificate and SSH host keys

pfcontext remembers both when it is installed and replaces them once after the next boot, so VMs deployed from one image do not share private keys. A certificate that is not the pfSense `GUI default` one and host keys changed after the installation are kept; SSH clients report the new host key. For a template, run `pfcontext-golden-image --all` after the installation and do not reboot in between: [golden image](INSTALL.md#3-golden-image-vm-template).

### 6.2 LAN DHCP

On a fresh installation pfcontext once removes the installer defaults: the DHCP server when its pool is exactly `192.168.1.100`–`192.168.1.199`, and the DHCPv6 server when its pool is exactly `::1000`–`::2000` and router advertisements are in `assist` mode (the advertisements are then switched off). Only these values are tested, so a server configured by hand with the same values is removed as well. Other settings are kept.

### 6.3 Disk

The root GPT ZFS/UFS partition is expanded automatically. No variable is read, so it cannot be switched off from the context, also not with `PF_CONTEXT=NO`. Each run checks the actual disk; for ZFS it also runs `zpool online -e` (safe to repeat). Unfinished or failed work is retried by the queue service.

### 6.4 First-boot marker

`/etc/context.d/firstboot` is written by pfcontext after the first run without errors; no variable controls it. `pfcontext-golden-image` removes it from a template and `--verify-clone` reports a clone where it is missing.

## 7. Trust

`context.sh` is run (`.`) as root in the shell of `ContextOnly` with `set -a`; the status of that command is not checked. Because of `set -a`, every variable it assigns (passwords included) is exported, so commands that `context.sh` itself runs see them; the same holds in the separate run that reads `PF_CONTEXT` (section 4) if the file uses `set -a` itself. With `PF_CONTEXT=NO`, an invalid `PF_CONTEXT` or a file that does not run to its end it is not run here; the value comes from a separate run of the file first (section 4). A fixed list of pfcontext's own variables is saved before and restored after, so the context cannot override them by accident. This is not a sandbox: functions, traps and other variables of the file are not isolated. Use only the ISO that OpenNebula generated and do not put unused secrets into the context. If a regular file `/mnt/context/context.sh` already exists, a normal run reads it even when the mount of the CD-ROM failed.
