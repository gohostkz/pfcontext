# Changelog

Short history of pfcontext. Versions 0.4.02–0.4.26 were experimental development builds without customer installations; upgrade compatibility is guaranteed only starting from the first published stable release. "Not tested" means no run on a real pfSense system.

## [0.5.14] - 2026-12-09
- Fixed: `pfcontext-golden-image --all` on a template with an own bridge `BRIDGEn` stopped on pfSense after removing the bridge from `config.xml` (the awk of pfSense, version 20250804, rejects a multi-line `-v` value: "newline in string"); the bridge line in `/etc/context.d/bridges` stayed and the admin password was not changed. The list of removed bridges is now read from a temporary file. Found by running the `pfcontext-golden-image` test suite on pfSense CE 2.9.2; the Linux tests did not show it because their awk accepts the value.
- Tests: the sandbox of `test_golden_image.sh` puts an `awk` in front that refuses a newline in a `-v` value like the awk of pfSense (new case 32; case 28 fails without the fix); file modes are read with `stat -c` or `stat -f`, so the suite runs on FreeBSD.
- 633 automated test cases passed in a full run; external command calls unchanged (384 / 262 / 330). On one pfSense CE 2.9.2 VM (one NIC): install over 0.5.04, runs, reboot and the golden-image suite passed; bridges were not created there. See `ROADMAP.md` (section 5).

## [0.5.13] - 2026-12-09
- **Not tested on pfSense.** New context variables `BRIDGE0`–`BRIDGE10` (`ETHx,ETHy`, two distinct NICs found by MAC) and `BRIDGEn_RSTP` (`YES` default, `NO`) write a two-port bridge into `config.xml` (early step and normal run); pfSense builds it at boot. On a running VM pfcontext creates only a missing bridge of its own through `etc/phpshellsessions/pfctxBridgeCreate` (the result is judged by the live state, because `interface_bridge_configure()` returns nothing) and never recreates or changes an existing one. Each bridge is validated alone; a rejected one logs one warning and leaves LAN, WAN and the other bridges as they are. Ownership: the description `pfcontext BRIDGEn #<id>` and a record in `/etc/context.d/bridges`. Firewall rules, `sysctl` and removal through the context are not handled. Details: `CONTEXT.md` 3.6.
- `iface-remap.sh`: the role of a bridge member whose NIC is missing is never bound to a NIC with another MAC; it keeps its device name or gets a free name of the same driver, and the result is checked so that no device belongs to two roles. A member without `spoofmac` (its NIC is unknown) is left on its device name, and only moves to a free name of the same driver when a role moved by MAC takes that name.
- `pfcontext-golden-image --all` removes the own bridges of pfcontext before the admin password is changed and refuses if `config.xml` references them or LAN/WAN sits on a bridge device; `--check` reports the same. The package has 23 files (new: `etc/phpshellsessions/pfctxBridgeCreate`).
- The clearing of the context variables on a rerun now also covers `NETWORK` and `BRIDGE*`.
- External command calls unchanged in the three measured mocked scenarios (384 / 262 / 330). 632 automated test cases passed in a full run. Not checked on pfSense: see `ROADMAP.md` (section 5).

## [0.5.12] - 2026-12-09
- On a VM without a `wan` role, `ETHx_GATEWAY` of a static `lan` NIC configures the gateway `LANGW` as the IPv4 default (normal run and early step). "No `wan`" means neither in the saved `config.xml` nor in the planned roles. The gateway must be a usable host of the static LAN subnet; otherwise one warning and it is not written. If the LAN subnet changes and no usable gateway is given, the links of a `LANGW` that becomes unreachable are removed from LAN and from the default; if `config.xml` cannot be read or written for that, they stay and a warning is logged. Otherwise the gateways stay as they are. The gateway step only adds a live default route when none exists, under `config.lock`, and never replaces or deletes one; a gateway change alone does not reload interfaces; in a run that reloads interfaces while a default route exists and the old `LANGW` is still reachable, the new one is not written. With a `wan` role the behaviour is unchanged. On existing VMs without WAN that already pass a usable LAN gateway, pfcontext attempts to configure `LANGW` on subsequent context runs after the upgrade. Details: `CONTEXT.md` 3.5.
- Without a `wan` role an interface described `WAN` at run time is no longer taken as the source of `WAN_GATEWAY`.
- External command calls unchanged in the three measured mocked scenarios with a `wan` role (384 / 262 / 330).
- 601 automated test cases passed in a full run. The released 0.5.12 package, one VM with pfSense CE 2.9.2 without a `wan` role, upgraded from 0.5.04 with `env PKG_UPGRADE=true pkg-static add -f`. Its context disc passes no LAN gateway, so manual runs used a temporary copy of the context: without a gateway nothing changed; with one, `LANGW` was created and the default route was added; a repeat changed nothing. After a reboot the default route was in place from `LANGW`, the boot service completed, the SSH host key was unchanged and a run with the real context left `config.xml` unchanged. With an earlier build of the same code: a gateway outside the subnet logged a warning and changed nothing; another gateway while a default route existed was written to `config.xml` and the live route stayed. Not checked: a gateway taken from the context disc itself (at boot or on the first start of a clone), a LAN subnet change, adding a WAN later, `pfcontext-golden-image --all`.

## [0.5.11] - 2026-12-09
- New context variable `PF_CONTEXT_LOG_LEVEL` (`OFF`, `ERROR`, `WARN`, `INFO` default, `DEBUG`) filters `/var/log/context.log`; actions and exit codes do not change. `ContextOnly` saves the accepted value in `/etc/context.d/loglevel` for the other scripts; unset, empty or `PF_CONTEXT=NO` removes it; an unknown value logs one warning and means `INFO`. While no level is saved, `ContextOnly` writes its three first lines only after reading the context, so `OFF` leaves a clean log empty on a normal first boot. Details: `CONTEXT.md`.
- `pfcontext-golden-image --all` and `pkg delete` remove the saved level file; upgrades keep it. If it cannot be removed or is not a regular file, `--all` stops with an error and `pkg delete` warns and leaves it.
- A warning that the level file could not be saved or removed is written at any level, also under `OFF`.
- No new external command calls (mocked baseline 384 / 262 / 330).
- 591 automated test cases passed in a full run. Released package, one VM with pfSense CE 2.9.2, upgraded from 0.5.04, context with `PF_CONTEXT_LOG_LEVEL='OFF'`: after a reboot with an emptied log `context.log` stayed empty, `/etc/context.d/loglevel` held `OFF`, the boot service completed and the SSH host keys, certificate and `config.xml` were unchanged; manual runs wrote nothing, with and without a saved level; `env PKG_UPGRADE=true pkg add -f` kept the level file and `pkg delete` removed it. `ERROR`, `WARN`, `INFO` and `DEBUG` were checked by calling the logger directly, not through the context. Not checked: these values set by the context, the first start of a clone, `pfcontext-golden-image --all`, a repository upgrade.

## [0.5.10] - 2026-12-08
- `pkg add -f`, and `pkg add` of a newer package, over an installed pfcontext are no longer treated as a new installation: the package asks `pkg(8)` whether it is already registered. Only a confirmed new installation remembers the web GUI certificate and SSH host keys and requests the one-time DHCP cleanup; one that cannot be confirmed plans nothing and says so. `pkg delete` followed by `pkg add` is a new installation. Packages 0.5.09 and older still need `env PKG_UPGRADE=true` (a rollback runs their scripts).
- A new installation now warns when the certificate or an SSH host key record could not be made. The SSH key record is written to a temporary file and renamed; a record or hold path that is not a regular file is refused (a FIFO could hang the installation).
- 579 automated test cases passed in a full run. Released package, one VM with pfSense CE 2.9.2, upgraded from 0.5.04: `pkg add` without `-f` and `pkg add -f` replaced nothing; `pkg delete` and `pkg add` recorded the certificate and both SSH host keys (the test records were removed before the reboot); after the reboot the SSH host keys, certificate and `config.xml` were unchanged and there were no errors; the rollback to 0.5.04 with `env PKG_UPGRADE=true` replaced nothing. Not checked: the replacement on clones of an image made with 0.5.10, a repository upgrade, an installation whose kind cannot be confirmed.

## [0.5.09] - 2026-12-07
- New context variable `PF_CONTEXT` (`YES`, `NO`; unset or empty means `YES`). `NO`: the context is ignored by the normal run, the early step, the early boot script and the `PFCTL=NO` watchdog; disk expansion, the one-time certificate and SSH host key replacement and the DHCP cleanup still run. Any other value rejects the whole run (`invalid_pf_context`, no retry). Details: `CONTEXT.md`.
- To read the value, `context.sh` is run in a separate shell with an empty environment and a time limit, before it is sourced. This also applies without `PF_CONTEXT`: a `context.sh` that does not run to its end or ends with an error status is now refused, and commands in it run more often.
- Four more external command calls per run than in 0.5.08 (mocked baseline 384 / 262 / 330); `xml` calls unchanged.
- 571 automated test cases passed in a full run. On pfSense CE 2.9.2 with builds of the 0.5.09 code, not with the released package (one clone): `NO` ignored a changed context and survived a reboot without changes, `YES` applied it without a reboot.

## [0.5.08] - 2026-12-07
- Fixes 0.5.07, where runs on pfSense CE 2.9.2 failed (`Failed reading interface roles`, nothing written to `config.xml`, retry queued): its xmlstarlet uses libxml2 2.15.3, which prints `&#xFFFD;` instead of a control character used as a separator. The separators of the batched reads are now printable tokens with a random part per run; without it the scripts change nothing.
- The early boot script `iface-remap.sh` leaves `config.xml` unchanged if a module fails to load.
- Two more external command calls per run than in 0.5.07 (mocked baseline 380 / 258 / 326); `xml` calls unchanged.
- `INSTALL.md`: upgrade, reinstall and rollback use `env PKG_UPGRADE=true pkg add -f`. Without the variable the package acts as a new installation: the next boot replaces the SSH host keys and a `GUI default` web GUI certificate; a VM without `dhcp.cleanup.done` can also get the first-installation DHCP cleanup (open in ROADMAP).
- 552 automated test cases passed in a full run. On pfSense CE 2.9.2 (one clone, upgraded from 0.5.04): repeated runs changed nothing, a DNS server and the LAN description changed by hand in `config.xml` were restored from the context, a reboot was clean. Also checked: a template prepared with `pfcontext-golden-image --all --clean-backups` and the first and second start of one clone (same LAN address and WAN MAC as the template VM). Not tested: an address or gateway change, a NIC added.

## [0.5.07] - 2026-12-07
- **Do not use: fails on pfSense CE 2.9.2 while reading `config.xml`. Use 0.5.08.**
- Fewer `xml` calls and `config.xml` reads: `xml sel`/`xml ed` calls are batched inside each stage (`net-state.sh`, `ContextOnly`, `pfctl.sh`). A batched read with a short or long output fails the step; reads after a write stay separate.
- Logging (`lock.sh`): a one-line message without control characters and without any redaction trigger no longer starts `tr`/`sed`.
- Measured on mocks with `tests/measure_baseline.sh` (first run / unchanged run / one changed interface), 0.5.06 → 0.5.07: external command calls 569 / 408 / 498 → 378 / 256 / 324; `xml sel` 59 / 47 / 59 → 24 / 16 / 18; live `config.xml` reads 28 / 12 / 18 → 15 / 7 / 13; `config.xml` writes unchanged (1 / 0 / 1).
- Duplicated code removed: one `ETHx_`/`ETHERNETx_` lookup (`pfctx_ctx_get`), one interface index list (`pfctx_ctx_eth_indices`), one list of protected control variables in `ContextOnly`. A `context.sh` that assigns or unsets that list now stops the run with exit code 2.
- Tests: assertions that passed by accident or skipped silently are fixed; shared `run_case()`/`skip_case()` and network mocks (`tests/lib_netmock.sh`); `test_config_concurrency` case 17 no longer depends on `/proc/locks`.
- 550 automated test cases passed in a full run. The tests did not show the failure on pfSense.

## [0.5.06] - 2026-12-06
- Early boot script `iface-remap.sh`: an `optN` role that is a member of a bridge (`bridges/bridged/members`) is no longer removed when its NIC is gone (a dangling bridge member would stay); the whole run changes nothing, like for a VLAN, QinQ, LAGG or PPP entry.
- `pfctx_net_is_virtual_iface` also treats netgraph `ng`, `ppp`, `pppoe`, `l2tp`, `pptp`, `vxlan`, `epair`, `stf`, `wlan` and `*_wlan` interfaces as virtual, so they are never taken for physical NICs.
- `eval` in context lookups: the interface index is accepted only if it consists of digits (`get_ctx_var`, `pfctx_dns_collect`); a value passed to `pfctx_dns_collect` was executed before.
- The legacy `ce28` (FreeBSD 15, CE 2.8) build target is removed from `build-package.sh`; `--target ce28` is refused. The test that compared two targets is removed, the other package tests run on FreeBSD 16.
- ShellCheck (CODE-9): 33 findings fixed or justified in place, 0 left with `shellcheck --format=json build-package.sh etc/context.d/ContextOnly etc/context.d/modules/* pkg/pkg-* tests/{lib_common,run}.sh usr/local/etc/rc.d/pfcontext.sh usr/local/sbin/pfcontext-golden-image` (ShellCheck 0.11.0). The retention of failed-event diagnostics in `lock.sh` no longer parses `ls`; the result is the same (the 5 newest stay).
- Tests: the suites run in parallel (`PFCTX_TEST_JOBS`), the cases of three large suites too (`PFCTX_CASE_JOBS`); the full run takes about 6 minutes instead of about 19. The mock cron/devd cases no longer depend on the terminal width or on a `nohup` start. `test_context_concurrency` case 11 (SIGTERM) failed in about 8% of runs on a loaded machine because it checked the lock and the temporary files before the held child command had ended; it now waits for them for a bounded time.
- 534 automated test cases passed in a full run (3 new, 1 removed). Not tested on pfSense.

## [0.5.05] - 2026-12-06
- Removed the context variable `FIRST_BOOT`: it only forced an empty first-boot block and wrote a log line. A value in `context.sh` is now ignored. The marker `/etc/context.d/firstboot` is written as before after the first run without errors, and `pfcontext-golden-image` still uses it. The log line of a repeated run is now "Not first boot (… exists), skipping first boot modules".
- `pkg-pre-install`: the warning about legacy `/etc/rc.initial` hooks no longer refers to a section of `INSTALL.md` that does not exist.
- Documentation: new `pfSense/CONTEXT.md` (reference of the supported context variables), shorter `README.md` and `INSTALL.md` (installation, upgrade and golden image only); outdated history removed from `ROADMAP.md`, `RELEASE_NOTES.md` and `CHANGELOG.md`.
- 533 automated test cases passed in a full run. Not tested on pfSense.

## [0.5.04] - 2026-12-05
- Found on a clone of a 0.5.03 image: the template's traces stayed in the VM (old configuration backups with the old password hash and addresses, system/auth/filter/gateway logs with the installation and the template's login, login records, the first line of `context.log`).
- `pfcontext-golden-image --all` now empties as its last step (before the shutdown) `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`, and deletes rotated copies (`name.N`, `name.NN`, `name.NNN`, also `.bz2`, `.gz`, `.xz`, `.zst`, also without the log itself). The final `Golden image prepared` line is written before the emptying, so `context.log` of the image is empty; the manifest stays (`--verify-clone` needs it).
- New option `--clean-backups` (only with `--all`) deletes `config-*.xml`, `backup.cache` and the `config.xml.*` copies of pfcontext in `/cf/conf/backup/` after the last write to `config.xml`; without it the backups stay and the run prints a note.
- Safety: symlinks and files with several hard links are skipped; a symlink instead of `/var/log`, `/var/log/nginx`, the directory of the context log or `/cf/conf/backup` (also a symlink or a hard-linked file inside it, with or without `--clean-backups`), and a hard-linked `context.log`, are refused before the first change (the plain `--check` reports it too; the state is checked again after the locks, without a log write); any failed emptying or removal stops the run with `cleanup incomplete` and the VM is not powered off (the hint to repeat keeps `--clean-backups`). A failing truncation no longer ends the shell silently. A repeat with `--keep-admin-password` keeps `admin_password_reset=yes` of an earlier manifest; a log name with glob characters is rotated literally.
- `INSTALL.md` lists what stays in a clone anyway (manifest, `dhcp.cleanup.done`, the install date, file dates, pool history, entries written by the shutdown itself).
- 533 automated test cases passed in a full run (3 new in `test_golden_image.sh`, 26 scenarios). Reviewed by two independent reviewers; their findings were fixed. Checked on pfSense CE 2.9.2 (one template prepared with `--all`, flags not recorded, one clone): no template backups or log lines in the clone, network and certificate from the context, `--verify-clone` passed; the shutdown records, the manifest and the package dates stay.

## [0.5.03] - 2026-12-04
- `WAN_IF` and `LAN_IF` are checked strictly: only `ETH0`–`ETH50` in upper case; blanks, quotes, signs and leading zeros inside the value are no longer dropped (`"ETH0 "` was accepted before).
- A wrong variable no longer stops the run: an invalid format, a missing or malformed `ETHx_MAC` or a MAC declared twice makes only that variable void (logged as `ignored (invalid_wan_if)` and so on, with the reason code in the text), and the other, correct variable is applied; the ignored role follows `TYPE` or `config.xml`. The same NIC for both roles, a NIC that is not present yet and a valid variable that takes the NIC of a role whose variable is ignored (the role would be lost) still stop the run, the last one as `ignored_<role>_if_conflict`, and so does a plan where two roles would share one NIC (`role_nic_conflict`), both before any live network step. A different `PASSWORD` can still be set by the boot service after such a network error. Applies to the early step and to the boot service.
- 530 automated test cases passed in a full run (3 new, 5 rewritten). On pfSense CE 2.9.2 (one clone) valid values, a swap of roles by MAC and an ignored `WAN_IF='eth2'` with a valid `LAN_IF` passed; the role conflicts are not tested on pfSense.

## [0.5.02] - 2026-12-04
- Early network context: `ContextOnly --early`, called from `/etc/rc.custom_boot_early` right after `iface-remap.sh` (before pfSense reads `config.xml`), writes only `config.xml` from the context: the `wan`/`lan`/`optN` roles and addresses, `WANGW`/`defaultgw4`, DNS servers, the host name and the WAN firewall blocks. It makes no live change (no `ifconfig`, route, `hostname`, `resolv.conf`, password, SSH, reload, queue, retry or first-boot marker) and leaves no apply intent; pfSense applies the addresses itself while it starts, so the first console menu already shows the context addresses. Without the CD-ROM, with an invalid network context, with another run or a package transaction active it changes nothing. `sync-conf.sh` does not write the apply intent in this mode. The package adds the second hook line (`pfcontext-early-context`), also on upgrade from 0.5.01, and `pkg delete` removes both.
- `pfcontext-golden-image --all` also removes, in the same `config.xml` commit, the addresses and gateways of physical WAN/LAN/OPT roles (including `dhcp`/`dhcp6`) and their `spoofmac`, all gateways and `defaultgw4/6`, static routes and DNS servers. VLAN, bridge, LAGG and tunnel roles are not changed. It refuses PPP-type interfaces, gateway groups, a firewall rule with a gateway, virtual IPs and an enabled DHCP server; it warns about NAT rules, aliases, static maps, host overrides and virtual interface entries.
- Cause found on a clone of an image with another WAN subnet (0.5.01, since 0.4.29): the live run treated the old default route disappearing during the address change as an error, left WAN and LAN unconfigured for about two minutes and applied the context only on the retry. The early run avoids it for a cold boot; the live path is unchanged and is listed in the ROADMAP.
- Early mode is stricter after review: it skips when the mount fails, the mount point is already used, an apply intent is pending, the gateway is not on-link for the planned WAN address, a configured role would be dropped or a NIC is gone or has another MAC; it unmounts on every exit and never reaches the live rollback. The image check now recognizes `pppoe0`/`ppp0` roles and refuses enabled DHCPv6/Router Advertisements; the hook lines are matched exactly, so an ambiguous or disabled hook file is left unchanged.
- 527 automated test cases passed in a full run (10 new). Not tested on pfSense.

## [0.5.01] - 2026-12-04
- New `pfcontext-golden-image` (`/usr/local/sbin`, the package now contains 22 files) prepares a template VM: no arguments prints the help; `--check` is a read-only readiness report; `--all` is the full preparation followed by power-off; `--verify-clone` is a read-only check of a deployed VM. `--all` replaces the `admin` password with an unstored random one by default (`--keep-admin-password` keeps it), clears the admin SSH keys, anonymizes `revision/username` and `revision/description`, resets a disabled SNMP community to `public` (one atomic `config.xml` commit through `_cfg_commit_file`, only when something changes), removes the pfcontext one-time state, the root shell history and the pkg cache, truncates `context.log`, writes `/etc/context.d/golden-image.manifest` and powers the VM off. Further options: `--no-poweroff`, `--dry-run`, `--yes`.
- Before any change it refuses a template that was rebooted after the installation, a replaced certificate or SSH host keys, a certificate that is not `GUI default`, and secret-like elements, extra users, CA, CRL, extra certificates or enabled SNMP in `config.xml` (only XML paths are printed, nothing is deleted automatically). It holds the run and resize locks and does not install or reinstall the package. Confirmation: `RESET` (default) or `YES` (`--keep-admin-password`) on a terminal, `--yes` without one.
- `sync-conf.sh` does not run its synchronization body when sourced by this script; `pkg-pre-deinstall` removes the manifest on a full removal. The minor version rises to 0.5 as the user decided.
- 517 automated test cases passed in a full run (21 new in `test_golden_image.sh`, 1 in `test_packaging.sh`). Not tested on pfSense.

## [0.4.45] - 2026-12-03
- New context variables `WAN_IF` and `LAN_IF` (`ETH0`–`ETH50`, upper case) give the `wan` and `lan` roles to the NIC whose MAC is in `ETHx_MAC`. Both are optional and have no default: without them `ETHx_TYPE` works as before. Set values are checked before any change: a value outside `ETH0`–`ETH50` (also an empty one), a missing or malformed `ETHx_MAC`, one NIC or MAC for both roles, or a MAC declared for another index rejects the run (permanent error); a NIC that is not present yet is retried; a role held by an unmanaged entry (VLAN, bridge) is not taken over. A contradicting `wan`/`lan` `TYPE` on another NIC is ignored with a warning and no longer costs a NIC its old role or reserves an `optN`. The role moves to a NIC only with `IP` and `MASK` set or when `config.xml` already binds it there. The DNS servers of the `WAN_IF` NIC come first. The WAN gateway is taken from the WAN named in `config.xml`.
- NICs are matched to `ETHx_MAC` by the permanent address (`hwaddr`), with `ether` as fallback, and an active `ether` that differs from the context MAC (an inherited `spoofmac`) is set to it. The WAN_IF/LAN_IF names are cleared when a run restarts itself.
- 495 automated test cases passed in a full run (17 new). Not tested on pfSense.

## [0.4.44] - 2026-12-02
- `ResizeZfs`: a run that resumes an interrupted one waits briefly and repeats `zpool online -e` once. If the pool is still smaller than its partition by more than max(1 GiB, 1/32 of the partition) (a full pool trails by less: ZFS rounds its size down to whole metaslabs), the run fails transiently and the queue retries it, instead of reporting "unchanged" and dropping the marker. Retried runs count as resumed too, so the check repeats on every attempt. A full pool is still reported as unchanged.
- The unused `phase` and `target` fields are no longer written to retry and failure records; a new test covers a resumed run; comments of the rewritten tests were corrected.
- 478 automated test cases passed in a full run. Not tested on pfSense.

## [0.4.43] - 2026-12-02
- Behaviour change in `ResizeZfs`: persisted phases and in-process repeat passes are removed. One marker, written before any disk command, keeps unfinished work; every run re-reads the disk and, for ZFS, always runs `zpool online -e`.
- Earlier failures no longer block new events; a new event runs at once and covers a scheduled retry; events arriving during a run are processed by `queue-runner.sh`. `PFCTX_RESIZE_MAX_RERUNS` is no longer used.
- 477 automated test cases passed in a full run; 12 disk expansion scenarios were rewritten for the new behaviour. Not tested on pfSense.

## [0.4.42] - 2026-12-01
- `ResizeZfs` restructured without an intended behaviour change: common failure, deferral, phase, "nothing to grow" and queue helpers; shallower GEOM label resolution that reads `glabel` once. The different `growfs` message patterns are kept.
- 477 automated test cases passed in a full run. Disk expansion is not tested on pfSense with this version.

## [0.4.41] - 2026-12-01
- A fresh installation also remembers the SSH host keys and replaces them once after the next boot, together with the web GUI certificate. Keys created on the image after the installation are replaced too; keys changed after it are kept.
- 477 automated test cases passed in a full run. Not tested on pfSense.

## [0.4.40] - 2026-12-01
- A fresh installation remembers the web GUI certificate and replaces it once after the next boot, so VMs deployed from one image get their own certificate and key. Only a pfSense `GUI default` certificate is replaced.
- The package now contains 21 files.
- 475 automated test cases passed in a full run. On pfSense CE 2.9.2: upgrade and replacement with a simulated installation record passed; a real fresh installation followed by power-off and start passed later on 2026-12-01; clones from an image are not tested.

## [0.4.39] - 2026-12-01
- The one-time cleanup of a fresh installation also removes the installer default LAN DHCPv6 server (pool `::1000`–`::2000`) and disables its `assist` router advertisements. DHCP and DHCPv6 are checked separately; other settings are kept.
- 473 automated test cases passed in a full run. The DHCPv6 cleanup was not tested before the release; it passed later on a fresh installation on pfSense CE 2.9.2.

## [0.4.38] - 2026-12-01
- New context variable `SSH_ENABLE` (`YES`/`NO`) turns Secure Shell on or off; unset leaves it unchanged.
- A fresh installation once removes the installer default LAN DHCP server (pool `192.168.1.100`–`192.168.1.199`); upgrades and user-defined pools are not touched.
- The package now contains 20 files.
- On pfSense CE 2.9.2: DHCP cleanup and `SSH_ENABLE=YES` with SSH already on passed; switching SSH was not tested in this version (checked later: enabling with 0.4.39, `NO` then `YES` with 0.4.40, by the log).

## [0.4.37] - 2026-11-30
- Fixed: runs triggered by `devd` or the queue no longer reconfigure the network while pfSense is booting; they are queued and applied once by the boot service. Reconfiguring during boot could move the LAN route to another interface and cut access.
- A warning is logged when two interfaces in the context have overlapping subnets.
- Install packages are published in the `packages/` directory of the repository.
- 470 automated test cases passed in a full run. On pfSense CE 2.9.2: replacing a NIC with one in the LAN subnet while powered off kept LAN access. First boot of a new VM is not tested.

## [0.4.36] - 2026-11-30
- Fixed: removing a NIC while the VM is off should no longer stop the boot at the interface assignment prompt: its `optN` assignment is removed early at boot. Other roles keep their numbers.
- Behaviour change: this removal happens only for an assignment with the default `OPTn` description whose MAC is neither present nor listed in the context; references such as firewall rules are not cleaned up.
- 468 automated test cases passed in a full run. On pfSense CE 2.9.2: boot after removing a NIC while the VM was off passed. Replacing a NIC within one power-off is not tested.

## [0.4.35] - 2026-11-30
- Fixed: after a NIC is removed, device names in `config.xml` are corrected by hardware MAC early at boot (via `/etc/rc.custom_boot_early`), so pfSense should not stop at the interface assignment prompt.
- Limitation: nothing is changed when the match is ambiguous (stale assignment on a reused name, VLAN/QinQ/LAGG/PPP references).
- 466 automated test cases passed in a full run. On pfSense CE 2.9.2: names were corrected at boot after a hot NIC removal and after a change of NIC model (Realtek to VirtIO).

## [0.4.34] - 2026-11-30
- Fixed: an OPT role is now bound to the NIC MAC address. Removing a NIC no longer shifts the following ones (previously `opt2` became `opt1` and took over its interface settings).
- Behaviour change: a new NIC gets the lowest free OPT number, including a gap left by a removed NIC. An explicit `TYPE=optN` still takes priority.
- 463 automated test cases passed in a full run. On pfSense CE 2.9.2: NIC removal, addition and a reboot without hardware changes passed.

## [0.4.33] - 2026-11-30
- Fixed: an existing OPT role with a leading zero (for example `opt08`) in `config.xml` no longer breaks OPT numbering.
- Fixed: the log record written when `lock.sh` cannot be loaded shows the installed version (or `unknown`) instead of a hardcoded `0.4.20`.
- A rejected `config.xml` with duplicated roles is no longer processed further. Code comments and project rules cleaned up.
- 461 automated test cases passed in a full run. On pfSense CE 2.9.2: upgrade, repeated runs and interface write passed.

## [0.4.32] - 2026-11-30
- Fixed: assignments on virtual interfaces (VLAN, bridge and others) are no longer removed when they use the same MAC as a NIC in the context. Such an assignment now keeps its role, so the context NIC may get an OPT role instead.
- Behaviour change: a `config.xml` with a duplicated interface role now rejects the update before any change; previously all copies were deleted and the role could be lost.
- 459 automated test cases passed in a full run. Not tested on a real system.

## [0.4.31] - 2026-11-29
- Fixed: an explicitly requested `TYPE=optN` is reserved, so a NIC without `TYPE` can no longer take it. Automatically assigned OPT numbers can differ from earlier versions.
- Only `wan`, `lan` and `opt1`–`opt9999` are recognized. Other values (`opt0`, `opt08`, `opt1x` …) now log a warning and get a free OPT role; some of them previously broke processing.
- 457 automated test cases passed in a full run. Not tested on a real system.

## [0.4.30] - 2026-11-29
- Fixed: saving an interface no longer rewrites unrelated settings in `config.xml`. Previously every `<enable>YES</enable>` in the file was emptied and every `<descr>` equal to the interface name was wrapped in CDATA; now only the managed interface is edited.
- 455 automated test cases passed in a full run. Not tested on a real system.

## [0.4.29] - 2026-11-29
- **Behaviour change:** without `PFCTL` (or with an empty value) the state of `pf` is no longer changed; previously such a run disabled the firewall. `NO`/`0` disables, `YES`/`1` enables.
- Corrected comments and documentation of `BLOCK_PRIVATE_NETWORKS`/`BLOCK_BOGON_NETWORKS` (`YES` enables blocking).
- Documentation in English; `INSTALL` renamed to `INSTALL.md`.
- 454 automated test cases passed in a full run. The behaviour change is not tested on a real system.

## [0.4.28] - 2026-11-28
- All keys of a multi-line `SSH_PUBLIC_KEY` are added to `config.xml` and `authorized_keys`; existing keys are kept, duplicates are not created, and one invalid line refuses the whole update.
- `devd` restarted after a package upgrade no longer inherits the run identifier.
- Tested on pfSense CE 2.9.2: adding SSH keys, password change, online ZFS expansion, persistence after a hard reset.

## [0.4.27] - 2026-11-28
- Lock ownership is provable: the lock holder itself owns the kernel lock (`lockf`/`flock` on a file descriptor).
- Rollback deletes the default route only when both the gateway and the interface match what this run installed.
- `authorized_keys` is not overwritten if the WebGUI changed it concurrently.

## 0.4.02–0.4.26

Experimental development builds without customer installations; the history is in git (`git log`).
