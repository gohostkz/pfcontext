# Changelog

Short history of pfcontext. Versions 0.4.02–0.4.26 were experimental development builds without customer installations; upgrade compatibility is guaranteed only starting from the first published stable release.

## [0.8.5] - 2026-12-18
- A change of the role number of a NIC by `ETHx_TYPE` is logged as `Renamed re0: opt6 → opt8 (192.168.201.15/24)`. Before, the log showed `Removed re0 → opt6 (…; role not in context plan)`, which read as a removal of the NIC. A role removed with its NIC is still logged as `Removed`.
- Documentation: with `PFCTL=YES` and a second interface, SSH and the WebGUI on WAN close at the next filter reload (pfSense adds its anti-lockout rule to WAN only with one interface); the verification history is in `VERIFICATION.md`.

## [0.8.4] - 2026-12-18
- The log of a refused network update now says what to do: for a `WAN_IF`/`LAN_IF` that selects a missing NIC, one NIC for both roles, or a role that would lose its NIC, it tells to remove the variable from the context or point it at an existing NIC (issue #6).
- The removal of a role (`lan` or `optN`) from `config.xml` is logged with the device, the address and the reason: `Removed vtnet1 → lan (10.1.1.1/24; role not in context plan)`. A role without a static address is logged as `no address`.

## [0.8.3] - 2026-12-18
- A change of `ETHx_ALIASy_*` on a running VM is applied to the interface at once, without a reboot: added addresses are configured, removed or changed ones are taken down. Only aliases of pfcontext are touched; the main address, other virtual IPs and the default route stay (issue #8).
- After such a change the packet filter is reloaded only while pf is enabled. With pf disabled it is not touched, and the reload is made once pf is enabled.
- An interrupted or failed change is finished by a later run.
- On an interface with a dynamic main address the first live IPv4 address is not taken down; a warning says that it goes away after a reboot or an interface reload.

## [0.8.2] - 2026-12-17
- A clone with another NIC model no longer stops at the interface prompt for this reason: a physical role of a prepared image whose device is absent moves to the NIC chosen by `WAN_IF`, `LAN_IF` or `ETHx_TYPE` in the early step; without them only before the first context run when one such role and one free context NIC remain, else it stays with a warning. Virtual interfaces never move (issue #4).
- `lan` is removed with its own aliases when NIC and aliases are gone from VM and context, as `optN` already was; `wan` is never removed (issue #5).
- `pfcontext-golden-image --all` also deletes rotated `utx.lastlogin`, physical address caches in `/var/db` and `/cf/conf/rules.debug.old` (issue #7).
- With `PFCTL=NO`, clone SSH host keys and GUI certificate are no longer left as template's: replacement (and DHCP cleanup) waits up to 3 seconds for the run lock held by `pfctl_off`, then rechecks.
- Documentation: `CONTEXT.md` is rewritten as a compact reference with one table of variables; `INSTALL.md`, `ROADMAP.md` and `CHANGELOG.md` are shortened and brought up to date; statements are corrected against the code.

## [0.8.1] - 2026-12-16
- 0.8.0 was not published on its own; 0.8.1 includes its changes (see below).
- An `optN` with a pfcontext alias and no `ETHx_TYPE` gets address changes again; 0.8.0 refused to move it (`alias_holds_role`) and left the new `ETHx_IP`/`ETHx_MASK` out of `config.xml`.
- Test suites no longer read the host context CD-ROM; tests with a stand-in `pkg` wait for its name.

## [0.8.0] - 2026-12-16
- New `ETHx_ALIASy_*` (IPv4/IPv6 global/ULA) write pfSense IP Alias VIPs into `config.xml` in early/normal runs; not configured live, active after reboot or interface reload. Unmasked alias takes main address mask in subnet, else refused; invalid values keep old address; absent/`EXTERNAL`/`DETACH` slot removes its VIP. References block change/removal (an alias becoming main address is still removed; only a `_vip` reference refuses); admin VIPs never changed; a role with alias does not move ([CONTEXT.md](CONTEXT.md)).
- `iface-remap.sh` keeps an `optN` of a missing NIC while it has a pfcontext alias; next run removes role and aliases when neither remains in context.
- `--all` removes pfcontext aliases before password change and refuses on foreign/referenced aliases. Documented `PASSWORD` over 72 bytes; short read or lost verified copy of `context.sh` is unreadable and retried.

## [0.7.1] - 2026-12-14
- Early-step log line no longer promises boot service applies context if pfSense stops at the interface assignment prompt.
- Without `wan`, skipped WAN `blockpriv`/`blockbogons` log at DEBUG instead of warning.
- The test suite can be run on pfSense CE itself and does not touch the host.

## [0.7.0] - 2026-12-13
- Omitting `BRIDGEn` removes own bridge and interface role in one config write, record `removing`; member roles and firewall rules stay. Refused with warning for `BRIDGEn=''`, references, unsupported fields, IP on live bridge, or MAC mismatch. Normal run destroys live bridge and drops record, retrying while `removing`; failure keeps both with warning. Last bridge removal deletes filtering tunables and resets live values when no admin tunable and live values are pfcontext's (`1/0` or `1/1`). Details: [CONTEXT.md](CONTEXT.md).
- Running own bridge changes in place: `BRIDGEn_RSTP` on/off and one-NIC swap (RSTP: new NIC down, STP, up; max two members without STP); both-NIC swap needs reboot. `--all` refuses while removal or swap is unfinished.

## [0.6.1] - 2026-12-12
- Own bridges filter on bridge interface: with accepted own bridge pfcontext writes `net.link.bridge.pfil_bridge=1` and `net.link.bridge.pfil_member=0` (description `pfcontext bridge filtering`) in same write as bridge and sets differing live values in normal run. Until rules are added on bridge interface, default deny closes it. Foreign bridge or admin tunables leave all unchanged with one warning; removing `BRIDGEn` leaves tunables. Details: [CONTEXT.md](CONTEXT.md).
- `--all` removes these tunables with own bridges; admin tunables stay; `--check` reports them.

## [0.6.0] - 2026-12-11
- Fixed ZFS root growth: when the partition grew by at least 1 MiB and `zpool online -e` added nothing, `ResizeZfs` logged `zpool_size_not_increased` and left `PARTIAL`. Now, if pool does not grow and `expandsize` is 0 before/after, trailing its partition by at most max(1 GiB, 1/32) counts as full (`UNCHANGED`); larger gap stays transient error and is retried when growth was expected (partition growth ≥1 MiB or resumed run). No retry inside that gap; UFS unchanged.

## [0.5.14] - 2026-12-09
- Fixed `--all` on a template with an own bridge stopping on pfSense after removing the bridge from `config.xml`: pfSense awk rejects a multi-line `-v` value ("newline in string"), leaving record and admin password unchanged. Removed-bridge list now comes from a temporary file.

## [0.5.13] - 2026-12-09
- New `BRIDGE0`–`BRIDGE10` (`ETHx,ETHy`, distinct MAC-matched NICs) and `BRIDGEn_RSTP` (`YES` default, `NO`) write a two-port bridge into `config.xml`; pfSense builds it at boot. Running VM only creates missing own bridge, never changes existing; each bridge validated alone, rejection logs one warning. Ownership: description `pfcontext BRIDGEn #<id>` and `/etc/context.d/bridges` record. Removal through context not handled yet ([CONTEXT.md](CONTEXT.md)).
- `iface-remap.sh` never moves missing bridge-member NIC to another MAC; keeps name or free same-driver name; member without `spoofmac` moves only when MAC-moved role takes its name. `--all` removes own bridges before password change, refuses references or LAN/WAN on bridge; new file `etc/phpshellsessions/pfctxBridgeCreate`; rerun clears `NETWORK`/`BRIDGE*`.

## [0.5.12] - 2026-12-09
- Without `wan` (saved/planned), `ETHx_GATEWAY` on static `lan` sets `LANGW` as IPv4 default in normal/early runs; usable host in static LAN subnet required, else warning and nothing written. On LAN subnet change without usable gateway, unreachable `LANGW` links removed from LAN/default; failed config read/write keeps them with warning. Step only adds live default route when none exists under `config.lock`, never replaces/deletes; gateway change alone does not reload; with existing default and reachable old `LANGW`, new one not written. Existing no-WAN VMs with usable LAN gateway attempt `LANGW` after upgrade ([CONTEXT.md](CONTEXT.md)). Without `wan`, runtime interface described `WAN` is no longer source of `WAN_GATEWAY`.

## [0.5.11] - 2026-12-09
- New `PF_CONTEXT_LOG_LEVEL` (`OFF`/`ERROR`/`WARN`/`INFO` default/`DEBUG`) filters `/var/log/context.log`; actions/exit codes unchanged. Accepted value in `/etc/context.d/loglevel`; unset, empty or `PF_CONTEXT=NO` removes it; unknown warns once, uses `INFO`. Before a saved level, first three lines written after reading context, so `OFF` leaves clean log empty on first boot. Details: [CONTEXT.md](CONTEXT.md).
- `--all` and `pkg delete` remove level file; upgrades keep it. Failed removal/non-regular file makes `--all` fail and `pkg delete` warn; save/remove warning at any level.

## [0.5.10] - 2026-12-08
- `pkg add -f` and `pkg add` of newer package over installed pfcontext are no longer new installs: package asks `pkg(8)` if registered. Only confirmed new install remembers GUI cert/SSH host keys and requests DHCP cleanup; unconfirmed plans nothing and says so. `pkg delete` + `pkg add` is new install. 0.5.09 and older still need `env PKG_UPGRADE=true` for rollback.
- New installation warns if certificate or SSH host key record could not be made; SSH key record is atomic, non-regular record/hold path refused.

## [0.5.09] - 2026-12-07
- New `PF_CONTEXT` (`YES`, `NO`; unset/empty is `YES`). `NO` ignores context in normal/early run, early script and `PFCTL=NO` watchdog; disk expansion, certificate/SSH key replacement and DHCP cleanup still run. Other value rejects whole run (`invalid_pf_context`, no retry). Details: [CONTEXT.md](CONTEXT.md).
- To read policy, `context.sh` runs in separate shell with empty environment/time limit before sourcing; applies without `PF_CONTEXT` too. File not reaching end or ending with error is refused; its commands run more often.

## [0.5.08] - 2026-12-07
- Fixes 0.5.07 pfSense CE 2.9.2 failure (`Failed reading interface roles`): its xmlstarlet/libxml2 2.15.3 prints `&#xFFFD;` instead of control separator; batched separators now printable random tokens, else scripts change nothing. `iface-remap.sh` leaves config unchanged if a module fails to load. `INSTALL.md`: upgrade/reinstall/rollback use `env PKG_UPGRADE=true pkg add -f`; without it package acts as new install.

## [0.5.07] - 2026-12-07
- **Do not use: fails on pfSense CE 2.9.2 reading `config.xml`. Use 0.5.08.**
- Fewer `xml` calls/reads: `xml sel`/`xml ed` batched inside stages; short/long batched read fails step, reads after write stay separate. Logging skips `tr`/`sed` for simple lines. Duplicates removed; `context.sh` assigning/unsetting protected variable list stops with exit 2.

## [0.5.06] - 2026-12-06
- `iface-remap.sh`: bridge-member `optN` no longer removed when NIC is gone (dangling member would stay); whole run changes nothing, like VLAN/QinQ/LAGG/PPP entries.
- `pfctx_net_is_virtual_iface` also treats `ng`/`ppp`/`pppoe`/`l2tp`/`pptp`/`vxlan`/`epair`/`stf`/`wlan`/`*_wlan` as virtual.
- `eval` context lookups accept interface index only if digits; `ce28` target removed; failed-event retention no longer parses `ls`.

## [0.5.05] - 2026-12-06
- Removed `FIRST_BOOT` (ignored now); `/etc/context.d/firstboot` still written after first error-free run and still used by `pfcontext-golden-image`. Repeated-run log line updated.
- `pkg-pre-install` legacy `/etc/rc.initial` warning no longer refers to missing `INSTALL.md` section.
- Documentation: compact [CONTEXT.md](CONTEXT.md), shorter `README.md` and `INSTALL.md`; outdated history removed.

## [0.5.04] - 2026-12-05
- Fixed template traces on 0.5.03 clones: old config backups, system/auth/filter/gateway logs, login records, first `context.log` line.
- `--all` last step before shutdown empties `/var/log/context.log`, `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log`, `utx.lastlogin`, and deletes rotated copies (`.N`/`.NN`/`.NNN`, optional `.bz2`/`.gz`/`.xz`/`.zst`, also missing log); final line before emptying; manifest stays. `--clean-backups` deletes `config-*.xml`, `backup.cache`, `config.xml.*`; else backups stay with note.
- Safety: symlinks/hard-linked files skipped; symlink at log/backup dirs or inside backup and hard-linked `context.log` refused before first change (`--check` too; rechecked after locks); failed cleanup stops `cleanup incomplete` with no poweroff. Repeat with `--keep-admin-password` keeps `admin_password_reset=yes`; glob log names literal. `INSTALL.md` lists what stays in a clone.

## [0.5.03] - 2026-12-04
- `WAN_IF`/`LAN_IF` checked strictly: only uppercase `ETH0`–`ETH50`; blanks, quotes, signs, leading zeros no longer dropped.
- Wrong variable no longer stops run: invalid format, missing/malformed `ETHx_MAC` or duplicate MAC voids only that variable (`ignored (invalid_wan_if)`); other valid variable applies, ignored role follows `TYPE`/config. Same NIC both roles, absent NIC, valid variable taking NIC of ignored role (`ignored_<role>_if_conflict`) or two roles sharing NIC (`role_nic_conflict`) stop before live steps. Different `PASSWORD` can still be set after such network error. Applies to early and boot service.

## [0.5.02] - 2026-12-04
- Early context (`ContextOnly --early` from `/etc/rc.custom_boot_early` after `iface-remap.sh`) writes only `config.xml`: roles, addresses, `WANGW`/`defaultgw4`, DNS, host name, WAN blocks; no live change or apply intent. pfSense applies addresses at start, so first console menu shows them. Without CD-ROM, invalid context, active run or package transaction nothing changes; package adds second hook on install/upgrade and removes both on delete.
- `--all` also removes one config commit: physical WAN/LAN/OPT addresses/gateways (`dhcp`/`dhcp6`), `spoofmac`, all gateways, `defaultgw4/6`, static routes, DNS; virtual roles unchanged. Refuses PPP, gateway groups, rule with gateway, VIPs, enabled DHCP; warns on NAT, aliases, static maps, host overrides, virtual entries.
- Live run on a clone with another WAN subnet (since 0.4.29) treated disappearing old default route as error and applied only on retry after ~2 minutes; early avoids on cold boot; live path unchanged (declined, [ROADMAP.md](ROADMAP.md)). Early skips failed/used mount, pending apply, off-link/off-subnet gateway, dropped role, missing/other-MAC NIC; unmounts every exit. Image check recognizes `pppoe0`/`ppp0` and refuses DHCPv6/RA.

## [0.5.01] - 2026-12-04
- New `pfcontext-golden-image` (`/usr/local/sbin`): no args help; `--check` readiness; `--all` prepare then power off; `--verify-clone` read-only check. `--all` replaces `admin` password with unstored random (`--keep-admin-password` keeps), clears admin SSH keys, anonymizes revision, resets disabled SNMP community to `public` in one commit, removes one-time state/root history/pkg cache, truncates `context.log`, writes `/etc/context.d/golden-image.manifest` and powers off; options `--no-poweroff`, `--dry-run`, `--yes`.
- Refuses before any change: rebooted template, replaced cert/SSH host keys, non-`GUI default` cert, secret-like elements, extra users, CA/CRL/extra certs, enabled SNMP (paths only printed); holds run/resize locks; does not install/reinstall. Confirmation `RESET`/`YES` or `--yes`.
- `sync-conf.sh` skips body when sourced by it; `pkg-pre-deinstall` removes manifest on full removal.

## [0.4.45] - 2026-12-03
- New `WAN_IF`/`LAN_IF` (`ETH0`–`ETH50`) give `wan`/`lan` to MAC-matched NIC; optional. Before changes: invalid format, missing/malformed MAC, one NIC/MAC for both or MAC for another index reject (permanent); absent NIC retried; unmanaged VLAN/bridge role not taken; contradicting `TYPE` ignored with warning. Role moves only with `IP`+`MASK` or already bound; DNS of WAN_IF NIC first; WAN gateway from config WAN. NICs matched by `hwaddr`, `ether` fallback; differing active `ether` (inherited `spoofmac`) set to it; selector names cleared on self-restart.

## [0.4.44] - 2026-12-02
- `ResizeZfs`: resumed run waits and repeats `zpool online -e`; if pool still trails partition by more than max(1 GiB, 1/32), transient failure and queue retry instead of unchanged/dropping marker; retried runs count as resumed; full pool still unchanged. Unused `phase`/`target` removed from retry/failure records.

## [0.4.43] - 2026-12-02
- `ResizeZfs`: persisted phases/repeat passes removed; one marker before disk commands keeps unfinished work; each run re-reads disk and ZFS runs `zpool online -e`. Earlier failures no longer block new events; new event runs at once covering scheduled retry; events during run processed by queue; `PFCTX_RESIZE_MAX_RERUNS` unused.

## [0.4.42] - 2026-12-01
- `ResizeZfs` restructured without intended behavior change; common helpers, shallower GEOM label resolution, `growfs` patterns kept.

## [0.4.41] - 2026-12-01
- Fresh installation also remembers SSH host keys and replaces them once after next boot with GUI cert; keys created on image after install replaced, keys changed later kept.

## [0.4.40] - 2026-12-01
- Fresh installation remembers GUI certificate and replaces it once after next boot so clones get own cert/key; only `GUI default` replaced.

## [0.4.39] - 2026-12-01
- Fresh-install cleanup also removes default LAN DHCPv6 server (`::1000`–`::2000`) and disables `assist` router advertisements; DHCP/DHCPv6 checked separately, other settings kept.

## [0.4.38] - 2026-12-01
- New `SSH_ENABLE` (`YES`/`NO`) turns SSH on/off; unset leaves unchanged. Fresh installation once removes default LAN DHCP server (`192.168.1.100`–`192.168.1.199`); upgrades/user pools untouched.

## [0.4.37] - 2026-11-30
- Fixed `devd`/queue runs reconfiguring network during boot; queued and applied once by boot service. Warning for two context interfaces with overlapping subnets. Install packages published in `packages/`.

## [0.4.36] - 2026-11-30
- Fixed removing a NIC while VM off stopping at assignment prompt: its `optN` removed early at boot, other roles keep numbers. Removal only for default `OPTn` description whose MAC is absent from host/context; references such as firewall rules stay.

## [0.4.35] - 2026-11-30
- Fixed after NIC removal device names in config corrected by hardware MAC early via `/etc/rc.custom_boot_early`. Limitation: nothing changed for ambiguous match (reused name, VLAN/QinQ/LAGG/PPP references).

## [0.4.34] - 2026-11-30
- Fixed OPT role bound to NIC MAC; removing NIC no longer shifts following roles. New NIC gets lowest free OPT number, including gaps; explicit `TYPE=optN` wins.

## [0.4.33] - 2026-11-30
- Fixed leading-zero OPT role (e.g. `opt08`) breaking numbering; missing `lock.sh` log shows installed version or `unknown`. Rejected config with duplicated roles no longer processed further.

## [0.4.32] - 2026-11-30
- Fixed virtual interface assignments no longer removed by context MAC match; such role kept, context NIC may get OPT. Duplicated interface role rejects update before any change; previously all copies deleted and role could be lost.

## [0.4.31] - 2026-11-29
- Explicit `TYPE=optN` reserved, so a NIC without `TYPE` cannot take it; automatic OPT numbers may differ. Only `wan`, `lan`, `opt1`–`opt9999` recognized; other values (`opt0`, `opt08`, `opt1x` …) warn and get free OPT; some previously broke processing.

## [0.4.30] - 2026-11-29
- Fixed saving an interface rewriting unrelated config settings (`<enable>`, `<descr>`); only managed interface edited.

## [0.4.29] - 2026-11-29
- **Behavior change:** without `PFCTL` (or empty) `pf` state no longer changed; `NO`/`0` disables, `YES`/`1` enables. Corrected docs of `BLOCK_PRIVATE_NETWORKS`/`BLOCK_BOGON_NETWORKS` (`YES` enables blocking). Documentation in English; `INSTALL` renamed to `INSTALL.md`.

## [0.4.28] - 2026-11-28
- Multi-line `SSH_PUBLIC_KEY` adds all keys to config and `authorized_keys`; existing keys kept, no duplicates, one invalid line refuses whole update. `devd` restarted after package upgrade no longer inherits run identifier.

## [0.4.27] - 2026-11-28
- Lock ownership provable (`lockf`/`flock` on descriptor). Rollback deletes default route only when gateway and interface match what this run installed. `authorized_keys` not overwritten if WebGUI changed it concurrently.

## 0.4.02–0.4.26

Experimental development builds without customer installations; history is in git (`git log`).
