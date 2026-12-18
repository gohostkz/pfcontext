# pfcontext — context variables

`context.sh` is a shell script; pfcontext reads only the variables listed here. Installation and golden image: [INSTALL.md](INSTALL.md). Example: [README](../README.md#quick-start). Known limitations: [ROADMAP.md §5](ROADMAP.md#5-known-limitations).

## 1. How the context is read

`context.sh` is read from the OpenNebula CD-ROM `/dev/cd0`; the `CONTEXT` label is only watched by the `devd` rule, not required for a readable file. Other devices are not read.

- **Early** (`ContextOnly --early`) runs before pfSense configures interfaces. It writes only `config.xml` (roles, addresses, WAN gateway or `LANGW`, bridges, aliases, DNS, host name, WAN blocks) without live changes, and saves or removes `/etc/context.d/loglevel`.
- **Normal** (boot service, `devd`, queue, manual `/etc/context.d/ContextOnly`) runs after interfaces are up. It applies password, SSH, `SSH_ENABLE`, `PFCTL` and reloads. Disk expansion is separate (§6).
- Variables not named for early apply only in normal, except `PF_CONTEXT`, `PF_CONTEXT_LOG_LEVEL` and `NETWORK`.

The normal run sources a verified private copy and rechecks `PF_CONTEXT`; an empty file applies like `YES`. A missing or unreadable file applies nothing and is retried later; without a CD, boot NIC repair still runs.

## 2. Common rules

- `x` is the NIC index, `y` the alias slot (`0`–`63`), `n` the bridge (`0`–`10`); they have no leading zeros and each NIC uses one `x`. `x` = `0`–`50` is checked for `WAN_IF` or `LAN_IF`, `BRIDGEn`, `ETHx_ALIASy_*`; other `ETHx_*` have no upper bound. `ETHERNETx_*` and `ETHERNETx_ALIASy_*` are compatible; non-empty `ETHx_*` wins, `_IP6` wins over `_IPV6`.
- Values are case-sensitive unless marked `ci` (case-insensitive). Unset or empty keeps current unless a row says otherwise; alias slot is absent when none of its family variables (`_IP`, `_IP6` or `_IPV6`, `_IP6_ULA`) is set.
- **refuse** rejects the update with an error and no retry (earlier changes stay); **skip** ignores only that variable, NIC or slot with a log record; **warn** logs a warning and uses its fallback.
- Overlapping subnets warn: routing is ambiguous and access may be lost.

## 3. Variables

### 3.1 Table

| Variable | Values | Default | Description |
| --- | --- | --- | --- |
| **Context Management** | | | |
| `PF_CONTEXT` | `YES`, `NO` (ci; `1`/`0` not accepted) | `YES` | `NO` ignores the context; automatic operations (§6) run except boot NIC repair and writing `firstboot`. Unfinished work applies on the next `YES` run without reboot. `YES`, unset or empty applies it; any other value or failed or timed-out `context.sh` is **refused**. |
| `PF_CONTEXT_LOG_LEVEL` | `OFF`, `ERROR`, `WARN`, `INFO`, `DEBUG` (ci) | `INFO` | Filters `/var/log/context.log`: `OFF` hides even errors and `DEBUG` shows all. A valid level is saved in `/etc/context.d/loglevel`; an unset or empty level, or `PF_CONTEXT=NO`, removes it. An invalid level removes it with one `WARN` and uses `INFO`. |
| `NETWORK` | exact `YES` | unset (off) | Exact `YES` enables bridge and alias changes. Other values preserve bridges and alias slots, but an own VIP promoted to the interface's main IPv4 address is removed. |
| **System** | | | |
| `SET_HOSTNAME` | letters, digits, `-`, `.`; max 253; no leading/trailing `.` or `-`, `..`, `.-` or `-.` | unset | Sets the host name (early: `config.xml` only). An invalid value **refuses** the whole update. |
| **Network** | | | |
| `WAN_IF` / `LAN_IF` | `ETH0`–`ETH50`, exact upper case | none (`ETHx_TYPE` applies) | Gives `wan` or `lan` to the `ETHx_MAC` NIC at this index. An invalid value is **skipped**. If the NIC is missing, no network assignment changes until corrected; remove it with its NIC (§3.2). |
| `ETHx_MAC` | MAC | none (no match) | Identifies the physical NIC; VLAN and bridge entries are not claimed by a MAC match. A duplicated role rejects the update; a duplicate MAC without `WAN_IF` or `LAN_IF` warns and the lower index wins. |
| `ETHx_TYPE` | `wan`, `lan`, `opt1`–`opt9999`, empty or other (ci) | empty | `wan` and `lan` go to the first requesting NIC; WAN and LAN outside context keep roles. `optN` is reserved; a taken role gives OPT. Empty keeps WAN or LAN unless another NIC requests it, else OPT. `opt0`, `opt08` and other invalid values **warn** and give OPT. **`TYPE` alone can remove an old assignment without replacement.** |
| `ETHx_IP` | IPv4 | unset | With `MASK`, it adds or moves an assignment: four octets without leading zeros are required; `0.0.0.0` and `255.255.255.255` are rejected. Supplying only `IP` or only `MASK`, or invalid input, **refuses** the update; both omitted keep config. |
| `ETHx_MASK` | dotted netmask | unset | Used with `IP`. Only a contiguous `/1`–`/32` mask is accepted; `/24` prefixes are not. |
| `ETHx_GATEWAY` | IPv4 | unset | Default gateway of the `wan` NIC. The early step writes nothing if it is outside the WAN subnet. On a `lan` NIC, see §3.5. An invalid value is **refused** on `wan`; on `lan` it only **warns**. |
| `ETHx_DNS` | space-separated IPv4/IPv6 | unset | Replaces the DNS list regardless of MAC: `WAN_IF` (else `TYPE=wan`) first, then numerically; duplicates are removed, at most four remain. Invalid, loopback, multicast and reserved addresses are **refused**; IPv6 link-local is rejected. |
| `WAN_GATEWAY` | IPv4 | unset | Used when the WAN NIC has no `ETHx_GATEWAY`; it sets `WANGW` and `defaultgw4`. Empty makes no change; invalid or no `wan` role is **refused**. |
| **Bridges** | | | |
| `BRIDGEn` | `ETHx,ETHy` (two distinct physical `ETH0`–`ETH50`, spaces allowed) | unset | Creates `BRIDGE<n>` in `config.xml` without IP on bridge or members. Other `n` warns and is ignored (§3.6). |
| `BRIDGEn_RSTP` | `YES`, `NO` (ci) | `YES` | Controls RSTP on the bridge. An invalid value **warns** and uses `YES`. |
| **Interface Aliases** | | | |
| `ETHx_ALIASy_IP` | IPv4 | unset (slot absent) | Alias IPv4 address. Loopback, link-local, multicast and reserved addresses are rejected. |
| `ETHx_ALIASy_MASK` | dotted netmask | omitted | Optional `/1`–`/32` mask. If omitted, the alias must be in the parent static IPv4 subnet or it **warns**. |
| `ETHx_ALIASy_NETWORK` | IPv4 network | no check | The optional check requires the alias inside `NETWORK/subnet_bits`; otherwise it is **skipped** with a warning. |
| `ETHx_ALIASy_IP6` / `ETHx_ALIASy_IPV6` | IPv6 | unset | Global (`2000::/3`) or ULA (`fc00::/7`) address. |
| `ETHx_ALIASy_IP6_ULA` | ULA IPv6 | unset | ULA (`fc00::/7`) address only; it is a separate bucket and conflicts with ULA in `_IP6`. |
| `ETHx_ALIASy_IP6_PREFIX_LENGTH` | integer `1`–`128` | omitted | An optional IPv6 prefix; if omitted, the alias must be in the parent static IPv6 subnet. No `/128` default. |
| `ETHx_ALIASy_EXTERNAL` | `yes`, `true`, `1` (ci) | normal | An external address creates no new VIP; an own VIP is removed if unreferenced (`INFO`). |
| `ETHx_ALIASy_DETACH` | any non-empty value | empty | No new VIP; an own VIP is removed if unreferenced. |
| `ETHx_ALIASy_MAC` | ignored | ignored | Not used. |
| **Authentication & Access** | | | |
| `PASSWORD` | plain text (§4) | unset | Sets the `admin` password (§4). |
| `PASSWORD_ROOT` | plain text (§4) | unset (falls back to `PASSWORD`) | Also sets the `admin` password, not `root`; non-empty overrides `PASSWORD` (§4). |
| `SSH_PUBLIC_KEY` | one OpenSSH key per line | unset | Keys are only **added** to `admin` and `/root/.ssh/authorized_keys`; a WebGUI-deleted key returns. An invalid or conflicting line **refuses** the update and skips `SSH_ENABLE`; a key does not enable SSH. |
| `SSH_ENABLE` | `YES`/`1`, `NO`/`0` (ci) | unset (SSH untouched) | Enables or disables SSH; port 22 on WAN is not opened (§5). |
| **Firewall** | | | |
| `PFCTL` | `YES`/`1`, `NO`/`0` (ci; whitespace/quotes kept) | unset (`pf` untouched) | `NO` **disables `pf`**, `YES` enables it (§5). With `pf` on and no allow rule on WAN, a second interface without `lan` leaves WAN without pfSense's anti-lockout rule; SSH and the WebGUI on WAN close at the next filter reload ([ROADMAP.md](ROADMAP.md#5-known-limitations)). |
| `BLOCK_PRIVATE_NETWORKS` / `BLOCK_BOGON_NETWORKS` | `YES`, `NO` (upper case only) | `YES` (empty = `YES`) | `YES` blocks private or bogon networks on WAN; other values are **refused**. |
| **Service Management** | | | |
| `RC_RELOAD_IFACE` | `YES`, `NO` | `NO` | Only exact `YES` forces `restartallwan`; other values are `NO` without warning. `NO` does not stop automatic restart when interfaces change. |
| `RC_RELOAD_ALL` | `YES`, `NO` | `NO` | Only exact `YES` runs `/etc/rc.reload_all` then `restartallwan`; replaces `RC_RELOAD_IFACE`. |

### 3.2 Roles (`WAN_IF`, `LAN_IF`) and clones

- An invalid variable is ignored and the other one applies. A `TYPE` that contradicts them is ignored with a warning. If a valid variable takes the other role's last NIC, two roles share a NIC, or both select one NIC, the whole update is **refused** and both roles stay. A role moves only to a NIC with `IP` and `MASK`, or one already bound in `config.xml`. When a refusal concerns `WAN_IF`/`LAN_IF` (missing NIC, one NIC for both, or the other role loses its NIC), the log says to remove the variable or point it at an existing NIC. A role removed from `config.xml` (for example with its detached NIC) logs `Removed <device> → <role> (<address>; <reason>)`; one that only changes its number on the same NIC (`ETHx_TYPE`) logs `Renamed <device>: <old> → <new> (<address>)`.
- A physical role from a `--all` clone is orphaned when its NIC is missing and its MAC unrecorded. Move it explicitly with `WAN_IF`, `LAN_IF` or `ETHx_TYPE=<role>` on a NIC with `IP` and `MASK`. Without explicit request it auto-moves only before first apply when `golden-image.manifest` exists and `firstboot` does not, with one unclaimed orphaned role and one free NIC with `IP` and `MASK`. Otherwise it stays on the missing device (other roles move) and logs `WARN Orphaned role ...`; give the clone a matching NIC.

### 3.3 Matching NICs and `optN`

Automatic `optN` roles are bound to the NIC MAC saved in `config.xml`. Removing a NIC frees its number, and a new NIC gets the lowest free number; an explicit `TYPE` takes priority. Firewall rules and references to a removed `optN` remain and apply to the card that later takes its number.

### 3.4 When a reboot is needed

A new or updated `LANGW` is added live only with no default route and an unambiguous LAN next hop; otherwise it needs reboot. A both-member bridge swap needs reboot. Alias changes apply live (§3.7). Reboot or interface reload is needed when an old own IPv4 alias is the first IPv4 on a dynamic main address (kept with a warning). On a disabled or absent interface the live change is skipped.

### 3.5 LAN gateway

Without a `wan` role in old or new configuration, `ETHx_GATEWAY` on static `lan` sets `LANGW`; remove it if unwanted. An invalid or off-subnet LAN gateway only warns and leaves gateways unchanged; a now-unreachable old `LANGW` may be detached after a LAN subnet change. Adding `wan` switches the default gateway to WAN; old gateway links need removal. **LAN with a gateway is WAN-type in pfSense**: Outbound NAT, `reply-to`, `route-to` and DNS Resolver ACLs may change.

### 3.6 Bridges (`BRIDGEn`)

- pfcontext manages only its own bridges. Members must be free physical NICs, not LAN, WAN, another bridge, VLAN, LAGG or PPP. Omitting `BRIDGEn` removes the bridge and its interface role; member NIC roles stay. An empty `BRIDGEn` keeps it; references in `config.xml` refuse removal.
- Bridge filtering is global. **Without a pass rule on the bridge interface the default deny blocks bridged traffic**; use `any` or explicit networks, not the bridge subnet.
- A normal run creates an absent bridge and changes RSTP or one member live; a missing member NIC keeps its role and may stop at the console. **`BRIDGEn_RSTP=NO` with both NICs in one L2 segment creates a switching loop.**

### 3.7 Interface aliases (`ETHx_ALIASy_*`)

- A normal run applies alias changes live without reboot: it adds addresses and takes down removed or changed ones. Only own aliases are touched; main address, other VIPs and default route stay. The filter reloads only after a change with `pf` enabled; when disabled it is untouched and reloads once enabled. Early boot is unchanged: aliases are written only to `config.xml`. Aliases need a static IPv4 parent role (IPv6: existing main IPv6) and no bridges or members. An invalid alias keeps the old VIP; for `/1`–`/30` it cannot be network or broadcast.
- A role with a remaining own VIP never moves; foreign VIPs do not pin roles. A foreign VIP is never changed, but its address conflicts with a new alias. VIP address or `_vip<uniqid>` references block replacement and removal. An own VIP that becomes the new main IPv4 address is removed unless a `_vip<uniqid>` reference refuses the update.
- If the same run changes interfaces, the `RC_RELOAD_IFACE` and `RC_RELOAD_ALL` rows decide the reload. A vanished `lan` or `optN` and its own VIPs are removed together when the NIC is absent and the context is valid, `NETWORK=YES`, the saved MAC is absent from host and context, all own VIP slots are absent (omitted, `DETACH` or `EXTERNAL`) and their VIPs are unreferenced, and no other VIP exists. Otherwise a warning keeps both; `wan` is never removed this way and other `lan` sections stay. For manual cleanup, delete the VIP in WebGUI and then the role.

## 4. Passwords

An empty or unchanged value is not written; a valid one is written even after a network failure and never rolled back. A value over 72 bytes refuses the normal context update with no retry: early networking stays, but password, SSH keys, `SSH_ENABLE` and later work are skipped; a golden clone can lose remote access; reset the password at the console.

## 5. Firewall and SSH

- `PFCTL`: other values do nothing. It is skipped after an earlier error; an earlier `NO` holds until `YES` or reboot. With `PF_CONTEXT=NO` it is not read, and an earlier `PFCTL=NO` is no longer held.
- `SSH_ENABLE` strips whitespace and quotes. `YES` enables SSH and reloads `sshd` and `pf`; `NO` removes the flag and stops the listener; established sessions stay open. Other values **warn** only; it is skipped after an earlier error, and a failed apply is retried.

## 6. Automatic operations

- **Web GUI certificate and SSH host keys.** pfcontext replaces a GUI certificate that matches its install record, and SSH host keys that match theirs (or predate this boot, for a type that had no record), once after the next boot. Other keys and certificates stay. For a template, run `pfcontext-golden-image --all` after installation without reboot ([INSTALL.md §3](INSTALL.md#3-golden-image-vm-template)).
- **LAN DHCP.** After fresh installation pfcontext removes the default LAN DHCP pool (`192.168.1.100`–`192.168.1.199`) and DHCPv6 pool (`::1000`–`::2000`, with Router Advertisements in `assist` mode) once. Hand-made identical values are removed; other settings stay.
- **Disk.** Root GPT ZFS and UFS expand automatically; no variable disables it, even `PF_CONTEXT=NO`. It runs at boot and on resize events; failures are retried by the queue.
- **First-boot marker.** `/etc/context.d/firstboot` is written after the first error-free run and not with `PF_CONTEXT=NO`.
- **Boot-time NIC repair.** Before pfSense checks interfaces, `iface-remap.sh` fixes device names by MAC and removes an `optN` absent from host and context described as `OPTn`; other settings are lost. An `optN` with an alias VIP stays for normal removal; an unreadable list removes none. Nothing changes with `PF_CONTEXT=NO`, an invalid policy or an unreadable CD. pfSense may still ask on the console if WAN or LAN lost its NIC, a card was replaced while off with a selector change, the context is unreadable, or a VLAN, QinQ, LAGG or PPP entry uses that device.

## 7. Trust

`context.sh` should only assign variables. It runs as root repeatedly (policy read, normal and early runs, boot repair, watchdog, queue); commands run every time. It is **not a sandbox**: functions, traps and variables are not isolated; assigned variables (passwords too) are exported. Background commands stop after 10 seconds; on pfSense one still running invalidates the policy. Use only OpenNebula context ISO and no unused secrets. The normal run does not source it in its main shell for `NO`, invalid or unreadable/incomplete policy; validation may still run it in isolation. The normal run sources a regular `/mnt/context/context.sh` from its verified copy even if mount failed.
