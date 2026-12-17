# Changelog

Short history of pfcontext. Versions 0.4.02–0.4.26 were experimental development builds without customer installations; upgrade compatibility is guaranteed only starting from the first published stable release.

## [0.8.2] - 2026-12-17
- A clone whose NIC model differs from the template (for example an image made on `re0`, a clone with `vtnet0`) no longer stops at the interface assignment prompt for this reason: a physical role of a prepared image whose device does not exist moves to the NIC selected by `WAN_IF`, `LAN_IF` or `ETHx_TYPE`, already in the early step. Without such a variable it moves only before the first context run and only when one such role and one free NIC of the context are left. Any other such role stays and is named in a warning. VLANs, bridges and other virtual interfaces are never moved (GitHub issue #4).
- The `lan` role is now removed together with its own aliases when its NIC and the aliases are gone from the VM and the context, as an `optN` already was; `wan` is never removed. When a role and its aliases stay, the warning gives the reason, for example `vip_referenced` or `mac_in_context` (issue #5).
- `pfcontext-golden-image --all` also deletes the rotated copies of `utx.lastlogin`, the cached addresses of the physical interfaces in `/var/db` and `/cf/conf/rules.debug.old` (issue #7).
- With `PFCTL=NO` the SSH host keys and the web GUI certificate of a clone are no longer left as those of the template: the one-time replacement (and the one-time DHCP cleanup) now waits up to 3 seconds for the run lock instead of skipping without a log line when the firewall job of the same minute holds it, and checks its conditions again after the wait.
- Documentation corrected against the code: when an alias becomes live without a reboot, what to do about a wrong `WAN_IF`/`LAN_IF`, `NETWORK`, `WAN_GATEWAY`, errors while reading virtual IPs, the output names of `build-package.sh`.

## [0.8.1] - 2026-12-16
- 0.8.0 was not published as a separate release: 0.8.1 includes its changes, among them the interface aliases `ETHx_ALIASy_*` (entry 0.8.0 in `pfSense/CHANGELOG.md`).
- An `optN` interface that has an alias of pfcontext and no `ETHx_TYPE` in the context now gets its address changes again. In 0.8.0 the run tried to move the NIC to another `optN`, refused that because of the alias (`alias_holds_role`) and left the new `ETHx_IP`/`ETHx_MASK` out of `config.xml`.
- The test suites no longer read the context CD-ROM of the machine they run on; a suite that would do so fails (`tests/README.md`). Tests that start a stand-in `pkg` process wait until it has its name.

## [0.8.0] - 2026-12-16
- New context variables `ETHx_ALIASy_*` (OpenNebula NIC aliases, IPv4 and IPv6 global/ULA) write pfSense IP Alias virtual IPs into `config.xml`, in the early step and in the normal run. pfcontext does not configure them live: they work after a reboot, or earlier if pfSense itself reloads the interface. An alias belongs to the NIC with the index `x`; without a mask it takes the mask of the main address if it is in that subnet, otherwise it is refused. An invalid value keeps the previous address; an alias that left the context (or has `EXTERNAL` or `DETACH`) is removed. Nothing is replaced or removed while `config.xml` refers to the alias (one exception: an alias whose address becomes the main address of a NIC is removed, and only a reference to the virtual IP itself refuses that change), virtual IPs of the administrator are never changed, and a role with an alias does not move to another NIC (`CONTEXT.md` 3.7).
- `iface-remap.sh` keeps the `optN` role of a missing NIC while it has an alias of pfcontext, on a device name that no NIC has; the next normal run removes the role together with its aliases when neither the NIC nor the aliases are in the context.
- `pfcontext-golden-image --all` removes the aliases of pfcontext before the admin password and refuses on other virtual IPs and on aliases that `config.xml` refers to.
- Documented what a `PASSWORD` over 72 bytes does: the early step still writes the network, the normal run stops before the password, SSH keys and `SSH_ENABLE`.
- A short read of `context.sh` (fewer bytes than its size) is now unreadable: nothing from the context is applied and the run is retried. The same happens when the verified copy of `context.sh` is lost before it is sourced.

## [0.7.1] - 2026-12-14
- The early step's log line no longer promises that the boot service applies the context when pfSense may stop at the interface assignment prompt first.
- Without a `wan` role the skipped WAN `blockpriv`/`blockbogons` settings are logged at DEBUG, not as a warning.
- The whole automated test suite now also runs on pfSense CE 2.9.2 itself, without touching the host (`tests/README.md`).

## [0.7.0] - 2026-12-13
- Own bridges are removed when `BRIDGEn` is left out of the context (normal run and early step, context read in full): the bridge and its bridge interface are removed from `config.xml` in one write, and its record in `/etc/context.d/bridges` becomes `removing`; member roles and firewall rules stay. Nothing is removed, with one warning, for `BRIDGEn=''`, when the bridge interface or `bridgeN` is referenced in `config.xml`, when the bridge interface holds fields pfcontext does not write, when the live bridge has an IP address or when the member MACs do not match the record. A normal run destroys the live bridge through the new package file `etc/phpshellsessions/pfctxBridgeDestroy` (only with exactly the recorded members and its description) and then drops the record; while the record is `removing` each normal run retries this, and if a check or the destroy fails the live bridge and the record stay (one warning). When no own bridge is left, the filtering System Tunables of pfcontext are removed from `config.xml`; the live values go back to the pfSense default only when no tunable of the administrator is set and the live values are the ones pfcontext set (`1/0`, or `1/1` after a partial revert). Details: `CONTEXT.md` 3.6.
- An own running bridge is changed in place with `ifconfig` instead of after a reboot: `BRIDGEn_RSTP` on or off, and a swap of one member NIC (record `transit` until done; with RSTP the new NIC joins down, gets STP and then comes up, so no more than two members ever pass traffic without STP). A swap of both NICs still applies after a reboot.
- `pfcontext-golden-image --all` refuses while a bridge removal or NIC swap is not finished (`removing` or `transit` record).

## [0.6.1] - 2026-12-12
- Own bridges `BRIDGEn` are now filtered on the bridge interface: with an accepted own bridge pfcontext writes the System Tunables `net.link.bridge.pfil_bridge=1` and `net.link.bridge.pfil_member=0` (description `pfcontext bridge filtering`) into `config.xml` in the same write as the bridge, and a normal run sets the live values that differ, `pfil_bridge` first. Bridged traffic then follows the rules of the bridge interface instead of the member interfaces; until rules are added there the bridge stays closed by the default deny rule. Nothing is changed, with one warning, when the VM has a bridge not owned by pfcontext or when either tunable is already set by the administrator. Removing `BRIDGEn` from the context leaves the tunables. Details: `CONTEXT.md` 3.6.
- `pfcontext-golden-image --all` removes these tunables with the own bridges (also when no own bridge is left); tunables of the administrator stay. `--check` reports them.

## [0.6.0] - 2026-12-11
- Fixed: on ZFS, when the root partition grew by 1 MiB or more and `zpool online -e` added nothing (seen on the first boot of a clone: about 4 MiB), `ResizeZfs` logged `zpool_size_not_increased` as an error and left the boot state `PARTIAL`; the queue retry then reported the pool at full size. Now, when the pool does not grow and `expandsize` is 0 before and after, a pool that trails its partition by at most max(1 GiB, 1/32 of the partition) counts as full (`UNCHANGED`); a larger gap is still an error and is retried when growth was expected (a partition growth of 1 MiB or more, or a resumed run). Inside that gap no retry is queued: after the one short retry of `zpool online -e` within the run, a growth the pool has not taken yet waits for the next event or boot. UFS is unchanged.

## [0.5.14] - 2026-12-09
- Fixed: `pfcontext-golden-image --all` on a template with an own bridge `BRIDGEn` stopped on pfSense after removing the bridge from `config.xml` (the awk of pfSense, version 20250804, rejects a multi-line `-v` value: "newline in string"); the bridge line in `/etc/context.d/bridges` stayed and the admin password was not changed. The list of removed bridges is now read from a temporary file.

## [0.5.13] - 2026-12-09
- New context variables `BRIDGE0`–`BRIDGE10` (`ETHx,ETHy`, two distinct NICs found by MAC) and `BRIDGEn_RSTP` (`YES` default, `NO`) write a two-port bridge into `config.xml` (early step and normal run); pfSense builds it at boot. On a running VM pfcontext creates only a missing bridge of its own through `etc/phpshellsessions/pfctxBridgeCreate` (the result is judged by the live state, because `interface_bridge_configure()` returns nothing) and never recreates or changes an existing one. Each bridge is validated alone; a rejected one logs one warning and leaves LAN, WAN and the other bridges as they are. Ownership: the description `pfcontext BRIDGEn #<id>` and a record in `/etc/context.d/bridges`. Firewall rules, `sysctl` and removal through the context are not handled. Details: `CONTEXT.md` 3.6.
- `iface-remap.sh`: the role of a bridge member whose NIC is missing is never bound to a NIC with another MAC; it keeps its device name or gets a free name of the same driver, and the result is checked so that no device belongs to two roles. A member without `spoofmac` (its NIC is unknown) is left on its device name, and only moves to a free name of the same driver when a role moved by MAC takes that name.
- `pfcontext-golden-image --all` removes the own bridges of pfcontext before the admin password is changed and refuses if `config.xml` references them or LAN/WAN sits on a bridge device; `--check` reports the same. New package file: `etc/phpshellsessions/pfctxBridgeCreate`.
- The clearing of the context variables on a rerun now also covers `NETWORK` and `BRIDGE*`.

## [0.5.12] - 2026-12-09
- On a VM without a `wan` role, `ETHx_GATEWAY` of a static `lan` NIC configures the gateway `LANGW` as the IPv4 default (normal run and early step). "No `wan`" means neither in the saved `config.xml` nor in the planned roles. The gateway must be a usable host of the static LAN subnet; otherwise one warning and it is not written. If the LAN subnet changes and no usable gateway is given, the links of a `LANGW` that becomes unreachable are removed from LAN and from the default; if `config.xml` cannot be read or written for that, they stay and a warning is logged. Otherwise the gateways stay as they are. The gateway step only adds a live default route when none exists, under `config.lock`, and never replaces or deletes one; a gateway change alone does not reload interfaces; in a run that reloads interfaces while a default route exists and the old `LANGW` is still reachable, the new one is not written. With a `wan` role the behaviour is unchanged. On existing VMs without WAN that already pass a usable LAN gateway, pfcontext attempts to configure `LANGW` on subsequent context runs after the upgrade. Details: `CONTEXT.md` 3.5.
- Without a `wan` role an interface described `WAN` at run time is no longer taken as the source of `WAN_GATEWAY`.

## [0.5.11] - 2026-12-09
- New context variable `PF_CONTEXT_LOG_LEVEL` (`OFF`, `ERROR`, `WARN`, `INFO` default, `DEBUG`) filters `/var/log/context.log`; actions and exit codes do not change. `ContextOnly` saves the accepted value in `/etc/context.d/loglevel` for the other scripts; unset, empty or `PF_CONTEXT=NO` removes it; an unknown value logs one warning and means `INFO`. While no level is saved, `ContextOnly` writes its three first lines only after reading the context, so `OFF` leaves a clean log empty on a normal first boot. Details: `CONTEXT.md`.
- `pfcontext-golden-image --all` and `pkg delete` remove the saved level file; upgrades keep it. If it cannot be removed or is not a regular file, `--all` stops with an error and `pkg delete` warns and leaves it. A warning that the level file could not be saved or removed is written at any level, also under `OFF`.

## [0.5.10] - 2026-12-08
- `pkg add -f`, and `pkg add` of a newer package, over an installed pfcontext are no longer treated as a new installation: the package asks `pkg(8)` whether it is already registered. Only a confirmed new installation remembers the web GUI certificate and SSH host keys and requests the one-time DHCP cleanup; one that cannot be confirmed plans nothing and says so. `pkg delete` followed by `pkg add` is a new installation. Packages 0.5.09 and older still need `env PKG_UPGRADE=true` (a rollback runs their scripts).
- A new installation now warns when the certificate or an SSH host key record could not be made. The SSH key record is written to a temporary file and renamed; a record or hold path that is not a regular file is refused (a FIFO could hang the installation).

## [0.5.09] - 2026-12-07
- New context variable `PF_CONTEXT` (`YES`, `NO`; unset or empty means `YES`). `NO`: the context is ignored by the normal run, the early step, the early boot script and the `PFCTL=NO` watchdog; disk expansion, the one-time certificate and SSH host key replacement and the DHCP cleanup still run. Any other value rejects the whole run (`invalid_pf_context`, no retry). Details: `CONTEXT.md`.
- To read the value, `context.sh` is run in a separate shell with an empty environment and a time limit, before it is sourced. This also applies without `PF_CONTEXT`: a `context.sh` that does not run to its end or ends with an error status is now refused, and commands in it run more often.

## [0.5.08] - 2026-12-07
- Fixes 0.5.07, where runs on pfSense CE 2.9.2 failed (`Failed reading interface roles`, nothing written to `config.xml`, retry queued): its xmlstarlet uses libxml2 2.15.3, which prints `&#xFFFD;` instead of a control character used as a separator. The separators of the batched reads are now printable tokens with a random part per run; without it the scripts change nothing.
- The early boot script `iface-remap.sh` leaves `config.xml` unchanged if a module fails to load.
- `INSTALL.md`: upgrade, reinstall and rollback use `env PKG_UPGRADE=true pkg add -f`; without the variable the package acts as a new installation (the next boot replaces the SSH host keys and a `GUI default` certificate).

## [0.5.07] - 2026-12-07
- **Do not use: fails on pfSense CE 2.9.2 while reading `config.xml`. Use 0.5.08.**
- Fewer `xml` calls and `config.xml` reads: `xml sel`/`xml ed` calls are batched inside each stage (`net-state.sh`, `ContextOnly`, `pfctl.sh`). A batched read with a short or long output fails the step; reads after a write stay separate.
- Logging (`lock.sh`): a one-line message without control characters and without any redaction trigger no longer starts `tr`/`sed`.
- Duplicated code removed: one `ETHx_`/`ETHERNETx_` lookup (`pfctx_ctx_get`), one interface index list (`pfctx_ctx_eth_indices`), one list of protected control variables in `ContextOnly`. A `context.sh` that assigns or unsets that list now stops the run with exit code 2.

## [0.5.06] - 2026-12-06
- Early boot script `iface-remap.sh`: an `optN` role that is a member of a bridge (`bridges/bridged/members`) is no longer removed when its NIC is gone (a dangling bridge member would stay); the whole run changes nothing, like for a VLAN, QinQ, LAGG or PPP entry.
- `pfctx_net_is_virtual_iface` also treats netgraph `ng`, `ppp`, `pppoe`, `l2tp`, `pptp`, `vxlan`, `epair`, `stf`, `wlan` and `*_wlan` interfaces as virtual, so they are never taken for physical NICs.
- `eval` in context lookups: the interface index is accepted only if it consists of digits (`get_ctx_var`, `pfctx_dns_collect`); a value passed to `pfctx_dns_collect` was executed before.
- The legacy `ce28` (FreeBSD 15, CE 2.8) build target is removed from `build-package.sh`; `--target ce28` is refused.
- Shell scripts of the package: ShellCheck findings fixed or justified in place. The retention of failed-event diagnostics in `lock.sh` no longer parses `ls`; the result is the same (the 5 newest stay).

## [0.5.05] - 2026-12-06
- Removed the context variable `FIRST_BOOT`: it only forced an empty first-boot block and wrote a log line. A value in `context.sh` is now ignored. The marker `/etc/context.d/firstboot` is written as before after the first run without errors, and `pfcontext-golden-image` still uses it. The log line of a repeated run is now "Not first boot (… exists), skipping first boot modules".
- `pkg-pre-install`: the warning about legacy `/etc/rc.initial` hooks no longer refers to a section of `INSTALL.md` that does not exist.
- Documentation: new `pfSense/CONTEXT.md` (reference of the supported context variables), shorter `README.md` and `INSTALL.md` (installation, upgrade and golden image only); outdated history removed from `ROADMAP.md`, `RELEASE_NOTES.md` and `CHANGELOG.md`.

## [0.5.04] - 2026-12-05
- Found on a clone of a 0.5.03 image: the template's traces stayed in the VM (old configuration backups with the old password hash and addresses, system/auth/filter/gateway logs with the installation and the template's login, login records, the first line of `context.log`).
- `pfcontext-golden-image --all` now empties as its last step (before the shutdown) `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`, and deletes rotated copies (`name.N`, `name.NN`, `name.NNN`, also `.bz2`, `.gz`, `.xz`, `.zst`, also without the log itself). The final `Golden image prepared` line is written before the emptying, so `context.log` of the image is empty; the manifest stays (`--verify-clone` needs it).
- New option `--clean-backups` (only with `--all`) deletes `config-*.xml`, `backup.cache` and the `config.xml.*` copies of pfcontext in `/cf/conf/backup/` after the last write to `config.xml`; without it the backups stay and the run prints a note.
- Safety: symlinks and files with several hard links are skipped; a symlink instead of `/var/log`, `/var/log/nginx`, the directory of the context log or `/cf/conf/backup` (also a symlink or a hard-linked file inside it, with or without `--clean-backups`), and a hard-linked `context.log`, are refused before the first change (the plain `--check` reports it too; the state is checked again after the locks, without a log write); any failed emptying or removal stops the run with `cleanup incomplete` and the VM is not powered off (the hint to repeat keeps `--clean-backups`). A failing truncation no longer ends the shell silently. A repeat with `--keep-admin-password` keeps `admin_password_reset=yes` of an earlier manifest; a log name with glob characters is rotated literally.
- `INSTALL.md` lists what stays in a clone anyway (manifest, `dhcp.cleanup.done`, the install date, file dates, pool history, entries written by the shutdown itself).

## [0.5.03] - 2026-12-04
- `WAN_IF` and `LAN_IF` are checked strictly: only `ETH0`–`ETH50` in upper case; blanks, quotes, signs and leading zeros inside the value are no longer dropped (`"ETH0 "` was accepted before).
- A wrong variable no longer stops the run: an invalid format, a missing or malformed `ETHx_MAC` or a MAC declared twice makes only that variable void (logged as `ignored (invalid_wan_if)` and so on, with the reason code in the text), and the other, correct variable is applied; the ignored role follows `TYPE` or `config.xml`. The same NIC for both roles, a NIC that is not present yet and a valid variable that takes the NIC of a role whose variable is ignored (the role would be lost) still stop the run, the last one as `ignored_<role>_if_conflict`, and so does a plan where two roles would share one NIC (`role_nic_conflict`), both before any live network step. A different `PASSWORD` can still be set by the boot service after such a network error. Applies to the early step and to the boot service.

## [0.5.02] - 2026-12-04
- Early network context: `ContextOnly --early`, called from `/etc/rc.custom_boot_early` right after `iface-remap.sh` (before pfSense reads `config.xml`), writes only `config.xml` from the context: the `wan`/`lan`/`optN` roles and addresses, `WANGW`/`defaultgw4`, DNS servers, the host name and the WAN firewall blocks. It makes no live change (no `ifconfig`, route, `hostname`, `resolv.conf`, password, SSH, reload, queue, retry or first-boot marker) and leaves no apply intent; pfSense applies the addresses itself while it starts, so the first console menu already shows the context addresses. Without the CD-ROM, with an invalid network context, with another run or a package transaction active it changes nothing. `sync-conf.sh` does not write the apply intent in this mode. The package adds the second hook line (`pfcontext-early-context`), also on upgrade from 0.5.01, and `pkg delete` removes both.
- `pfcontext-golden-image --all` also removes, in the same `config.xml` commit, the addresses and gateways of physical WAN/LAN/OPT roles (including `dhcp`/`dhcp6`) and their `spoofmac`, all gateways and `defaultgw4/6`, static routes and DNS servers. VLAN, bridge, LAGG and tunnel roles are not changed. It refuses PPP-type interfaces, gateway groups, a firewall rule with a gateway, virtual IPs and an enabled DHCP server; it warns about NAT rules, aliases, static maps, host overrides and virtual interface entries.
- Cause found on a clone of an image with another WAN subnet (since 0.4.29): the live run treated the old default route disappearing during the address change as an error and applied the context only on the retry, after about two minutes. The early run avoids it for a cold boot; the live path is unchanged (declined, see `ROADMAP.md`).
- Early mode skips when the mount fails, the mount point is already used, an apply intent is pending, the gateway is not on-link for the planned WAN address, a configured role would be dropped or a NIC is gone or has another MAC; it unmounts on every exit and never reaches the live rollback. The image check now recognizes `pppoe0`/`ppp0` roles and refuses enabled DHCPv6/Router Advertisements; the hook lines are matched exactly, so an ambiguous or disabled hook file is left unchanged.

## [0.5.01] - 2026-12-04
- New `pfcontext-golden-image` (`/usr/local/sbin`) prepares a template VM: no arguments prints the help; `--check` is a read-only readiness report; `--all` is the full preparation followed by power-off; `--verify-clone` is a read-only check of a deployed VM. `--all` replaces the `admin` password with an unstored random one by default (`--keep-admin-password` keeps it), clears the admin SSH keys, anonymizes `revision/username` and `revision/description`, resets a disabled SNMP community to `public` (one atomic `config.xml` commit through `_cfg_commit_file`, only when something changes), removes the pfcontext one-time state, the root shell history and the pkg cache, truncates `context.log`, writes `/etc/context.d/golden-image.manifest` and powers the VM off. Further options: `--no-poweroff`, `--dry-run`, `--yes`.
- Before any change it refuses a template that was rebooted after the installation, a replaced certificate or SSH host keys, a certificate that is not `GUI default`, and secret-like elements, extra users, CA, CRL, extra certificates or enabled SNMP in `config.xml` (only XML paths are printed, nothing is deleted automatically). It holds the run and resize locks and does not install or reinstall the package. Confirmation: `RESET` (default) or `YES` (`--keep-admin-password`) on a terminal, `--yes` without one.
- `sync-conf.sh` does not run its synchronization body when sourced by this script; `pkg-pre-deinstall` removes the manifest on a full removal.

## [0.4.45] - 2026-12-03
- New context variables `WAN_IF` and `LAN_IF` (`ETH0`–`ETH50`, upper case) give the `wan` and `lan` roles to the NIC whose MAC is in `ETHx_MAC`. Both are optional and have no default: without them `ETHx_TYPE` works as before. Set values are checked before any change: a value outside `ETH0`–`ETH50` (also an empty one), a missing or malformed `ETHx_MAC`, one NIC or MAC for both roles, or a MAC declared for another index rejects the run (permanent error); a NIC that is not present yet is retried; a role held by an unmanaged entry (VLAN, bridge) is not taken over. A contradicting `wan`/`lan` `TYPE` on another NIC is ignored with a warning and no longer costs a NIC its old role or reserves an `optN`. The role moves to a NIC only with `IP` and `MASK` set or when `config.xml` already binds it there. The DNS servers of the `WAN_IF` NIC come first. The WAN gateway is taken from the WAN named in `config.xml`.
- NICs are matched to `ETHx_MAC` by the permanent address (`hwaddr`), with `ether` as fallback, and an active `ether` that differs from the context MAC (an inherited `spoofmac`) is set to it. The WAN_IF/LAN_IF names are cleared when a run restarts itself.

## [0.4.44] - 2026-12-02
- `ResizeZfs`: a run that resumes an interrupted one waits briefly and repeats `zpool online -e` once. If the pool is still smaller than its partition by more than max(1 GiB, 1/32 of the partition) (a full pool trails by less: ZFS rounds its size down to whole metaslabs), the run fails transiently and the queue retries it, instead of reporting "unchanged" and dropping the marker. Retried runs count as resumed too, so the check repeats on every attempt. A full pool is still reported as unchanged.
- The unused `phase` and `target` fields are no longer written to retry and failure records.

## [0.4.43] - 2026-12-02
- Behaviour change in `ResizeZfs`: persisted phases and in-process repeat passes are removed. One marker, written before any disk command, keeps unfinished work; every run re-reads the disk and, for ZFS, always runs `zpool online -e`.
- Earlier failures no longer block new events; a new event runs at once and covers a scheduled retry; events arriving during a run are processed by `queue-runner.sh`. `PFCTX_RESIZE_MAX_RERUNS` is no longer used.

## [0.4.42] - 2026-12-01
- `ResizeZfs` restructured without an intended behaviour change: common failure, deferral, phase, "nothing to grow" and queue helpers; shallower GEOM label resolution that reads `glabel` once. The different `growfs` message patterns are kept.

## [0.4.41] - 2026-12-01
- A fresh installation also remembers the SSH host keys and replaces them once after the next boot, together with the web GUI certificate. Keys created on the image after the installation are replaced too; keys changed after it are kept.

## [0.4.40] - 2026-12-01
- A fresh installation remembers the web GUI certificate and replaces it once after the next boot, so VMs deployed from one image get their own certificate and key. Only a pfSense `GUI default` certificate is replaced.

## [0.4.39] - 2026-12-01
- The one-time cleanup of a fresh installation also removes the installer default LAN DHCPv6 server (pool `::1000`–`::2000`) and disables its `assist` router advertisements. DHCP and DHCPv6 are checked separately; other settings are kept.

## [0.4.38] - 2026-12-01
- New context variable `SSH_ENABLE` (`YES`/`NO`) turns Secure Shell on or off; unset leaves it unchanged.
- A fresh installation once removes the installer default LAN DHCP server (pool `192.168.1.100`–`192.168.1.199`); upgrades and user-defined pools are not touched.

## [0.4.37] - 2026-11-30
- Fixed: runs triggered by `devd` or the queue no longer reconfigure the network while pfSense is booting; they are queued and applied once by the boot service. Reconfiguring during boot could move the LAN route to another interface and cut access.
- A warning is logged when two interfaces in the context have overlapping subnets.
- Install packages are published in the `packages/` directory of the repository.

## [0.4.36] - 2026-11-30
- Fixed: removing a NIC while the VM is off should no longer stop the boot at the interface assignment prompt: its `optN` assignment is removed early at boot. Other roles keep their numbers.
- Behaviour change: this removal happens only for an assignment with the default `OPTn` description whose MAC is neither present nor listed in the context; references such as firewall rules are not cleaned up.

## [0.4.35] - 2026-11-30
- Fixed: after a NIC is removed, device names in `config.xml` are corrected by hardware MAC early at boot (via `/etc/rc.custom_boot_early`), so pfSense should not stop at the interface assignment prompt.
- Limitation: nothing is changed when the match is ambiguous (stale assignment on a reused name, VLAN/QinQ/LAGG/PPP references).

## [0.4.34] - 2026-11-30
- Fixed: an OPT role is now bound to the NIC MAC address. Removing a NIC no longer shifts the following ones (previously `opt2` became `opt1` and took over its interface settings).
- Behaviour change: a new NIC gets the lowest free OPT number, including a gap left by a removed NIC. An explicit `TYPE=optN` still takes priority.

## [0.4.33] - 2026-11-30
- Fixed: an existing OPT role with a leading zero (for example `opt08`) in `config.xml` no longer breaks OPT numbering.
- Fixed: the log record written when `lock.sh` cannot be loaded shows the installed version (or `unknown`) instead of a hardcoded `0.4.20`.
- A rejected `config.xml` with duplicated roles is no longer processed further.

## [0.4.32] - 2026-11-30
- Fixed: assignments on virtual interfaces (VLAN, bridge and others) are no longer removed when they use the same MAC as a NIC in the context. Such an assignment now keeps its role, so the context NIC may get an OPT role instead.
- Behaviour change: a `config.xml` with a duplicated interface role now rejects the update before any change; previously all copies were deleted and the role could be lost.

## [0.4.31] - 2026-11-29
- Fixed: an explicitly requested `TYPE=optN` is reserved, so a NIC without `TYPE` can no longer take it. Automatically assigned OPT numbers can differ from earlier versions.
- Only `wan`, `lan` and `opt1`–`opt9999` are recognized. Other values (`opt0`, `opt08`, `opt1x` …) now log a warning and get a free OPT role; some of them previously broke processing.

## [0.4.30] - 2026-11-29
- Fixed: saving an interface no longer rewrites unrelated settings in `config.xml`. Previously every `<enable>YES</enable>` in the file was emptied and every `<descr>` equal to the interface name was wrapped in CDATA; now only the managed interface is edited.

## [0.4.29] - 2026-11-29
- **Behaviour change:** without `PFCTL` (or with an empty value) the state of `pf` is no longer changed; previously such a run disabled the firewall. `NO`/`0` disables, `YES`/`1` enables.
- Corrected comments and documentation of `BLOCK_PRIVATE_NETWORKS`/`BLOCK_BOGON_NETWORKS` (`YES` enables blocking).
- Documentation in English; `INSTALL` renamed to `INSTALL.md`.

## [0.4.28] - 2026-11-28
- All keys of a multi-line `SSH_PUBLIC_KEY` are added to `config.xml` and `authorized_keys`; existing keys are kept, duplicates are not created, and one invalid line refuses the whole update.
- `devd` restarted after a package upgrade no longer inherits the run identifier.

## [0.4.27] - 2026-11-28
- Lock ownership is provable: the lock holder itself owns the kernel lock (`lockf`/`flock` on a file descriptor).
- Rollback deletes the default route only when both the gateway and the interface match what this run installed.
- `authorized_keys` is not overwritten if the WebGUI changed it concurrently.

## 0.4.02–0.4.26

Experimental development builds without customer installations; the history is in git (`git log`).
