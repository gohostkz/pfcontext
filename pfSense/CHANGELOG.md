# Changelog

Short history of pfcontext. Versions 0.4.02–0.4.26 were experimental development builds without customer installations; upgrade compatibility is guaranteed only starting from the first published stable release. "Not tested" means no run on a real pfSense system.

## [0.5.04] - 2026-12-05
- Documentation after the release (no new version): the README has a table of all OpenNebula context variables (checked against the OpenNebula 7.4 documentation) with the meaning and what pfcontext does with each; a note that a MAC in the context, even in an ignored variable, keeps an `optN` assignment at boot.
- Found on a clone of a 0.5.03 image: the template's traces stayed in the VM (old configuration backups with the old password hash and addresses, system/auth/filter/gateway logs with the installation and the template's login, login records, the first line of `context.log`).
- `pfcontext-golden-image --all` now empties as its last step (before the shutdown) `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`, and deletes rotated copies (`name.N`, `name.NN`, `name.NNN`, also `.bz2`, `.gz`, `.xz`, `.zst`, also without the log itself). The final `Golden image prepared` line is written before the emptying, so `context.log` of the image is empty; the manifest stays (`--verify-clone` needs it).
- New option `--clean-backups` (only with `--all`) deletes `config-*.xml`, `backup.cache` and the `config.xml.*` copies of pfcontext in `/cf/conf/backup/` after the last write to `config.xml`; without it the backups stay and the run prints a note.
- Safety: symlinks and files with several hard links are skipped; a symlink instead of `/var/log`, `/var/log/nginx`, the directory of the context log or `/cf/conf/backup` (also a symlink or a hard-linked file inside it, with or without `--clean-backups`), and a hard-linked `context.log`, are refused before the first change (the plain `--check` reports it too; the state is checked again after the locks, without a log write); any failed emptying or removal stops the run with `cleanup incomplete` and the VM is not powered off (the hint to repeat keeps `--clean-backups`). A failing truncation no longer ends the shell silently. A repeat with `--keep-admin-password` keeps `admin_password_reset=yes` of an earlier manifest; a log name with glob characters is rotated literally.
- `INSTALL.md` lists what stays in a clone anyway (manifest, `dhcp.cleanup.done`, the install date, file dates, pool history, entries written by the shutdown itself).
- 533 automated test cases passed in a full run (3 new in `test_golden_image.sh`, 26 scenarios). Reviewed by two independent reviewers; their findings were fixed. Checked on pfSense CE 2.9.2 (one template prepared with `--all`, one clone): no template backups or log lines in the clone, network and certificate from the context, `--verify-clone` passed; the shutdown records, the manifest and the package dates stay.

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
- pfSense CE 2.8.x is no longer supported; its package was removed from `packages/`.

## [0.4.37] - 2026-11-30
- Fixed: runs triggered by `devd` or the queue no longer reconfigure the network while pfSense is booting; they are queued and applied once by the boot service. Reconfiguring during boot could move the LAN route to another interface and cut access.
- A warning is logged when two interfaces in the context have overlapping subnets.
- Install packages are published in the `packages/` directory of the repository.
- 470 automated test cases passed in a full run. On pfSense CE 2.9.2: replacing a NIC with one in the LAN subnet while powered off kept LAN access. First boot of a new VM and CE 2.8.x are not tested.

## [0.4.36] - 2026-11-30
- Fixed: removing a NIC while the VM is off should no longer stop the boot at the interface assignment prompt: its `optN` assignment is removed early at boot. Other roles keep their numbers.
- Behaviour change: this removal happens only for an assignment with the default `OPTn` description whose MAC is neither present nor listed in the context; references such as firewall rules are not cleaned up.
- 468 automated test cases passed in a full run. On pfSense CE 2.9.2: boot after removing a NIC while the VM was off passed. Replacing a NIC within one power-off and CE 2.8.x are not tested.

## [0.4.35] - 2026-11-30
- Fixed: after a NIC is removed, device names in `config.xml` are corrected by hardware MAC early at boot (via `/etc/rc.custom_boot_early`), so pfSense should not stop at the interface assignment prompt.
- Limitation: nothing is changed when the match is ambiguous (stale assignment on a reused name, VLAN/QinQ/LAGG/PPP references).
- Known issue: if a NIC is removed while the VM is off, the boot still stops at the console assignment prompt, because its saved assignment is removed too late.
- 466 automated test cases passed in a full run. On pfSense CE 2.9.2: names were corrected at boot after a hot NIC removal and after a change of NIC model (Realtek to VirtIO). CE 2.8.x not tested.

## [0.4.34] - 2026-11-30
- Fixed: an OPT role is now bound to the NIC MAC address. Removing a NIC no longer shifts the following ones (previously `opt2` became `opt1` and took over its interface settings).
- Behaviour change: a new NIC gets the lowest free OPT number, including a gap left by a removed NIC. An explicit `TYPE=optN` still takes priority.
- Known issue: after a NIC is removed, a reboot that renames the remaining devices can stop pfSense at the console interface assignment prompt.
- 463 automated test cases passed in a full run. On pfSense CE 2.9.2: NIC removal, addition and a reboot without hardware changes passed. CE 2.8.x not tested.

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

## [0.4.26] - 2026-11-27
- Safer GPT handling and disk lock retention while a disk tool is still running.
- `pkg` hooks hardened against concurrent transactions, PID reuse and the `pkg` process reaper.
- Safe migration of the legacy `/etc/cron.d/context.pkgsave`; atomic package repository build.

## [0.4.25] - 2026-11-27
- Disk expansion: correct geometry for 4Kn and disks over 2 TiB, handling of delayed GEOM updates, fail-closed treatment of GPT `[MODIFIED]`.
- Result statuses are reported only after measured size changes; hardened lock and process life cycle.

## [0.4.24] - 2026-11-27
- Fixed saving of `config.xml` after a password change.
- Consistency between the XML commit and runtime apply, targeted rollback on signals, bounded backup rotation, no secrets in process arguments or environment.

## [0.4.23] - 2026-11-27
- Recovery of a stale boot state, safer event acknowledgement, `devd` rule priorities, `pf` marker crash window.

## [0.4.22] - 2026-11-27
- Protection of interface assignments when the interface list is incomplete; resize lock held for the lifetime of the disk tool; consistent `pf` state and marker.

## [0.4.21] - 2026-11-27
- Internal cleanup: fewer duplicate functions and external processes; shared test helpers.

## [0.4.20] - 2026-11-27
- Root disk expansion rebuilt: the device is detected from the mounted `/`, sizes are verified before and after, recovery after interruption.

## [0.4.19] - 2026-11-26
- Unified logging with secret redaction and native log rotation through `newsyslog`.

## [0.4.18] - 2026-11-26
- Pending DNS changes survive failures and are no longer reported as successful when they are not.

## [0.4.17] - 2026-11-26
- DNS handling aligned with pfSense (resolver, forwarder, DHCP), with rollback of `resolv.conf`.

## [0.4.16] - 2026-11-26
- Separate builds for CE 2.8.x and CE 2.9.x; protection against races between package operations and running scripts; safe removal with `PFCTL=NO`.

## [0.4.15] - 2026-11-26
- First FreeBSD `pkg` packaging with lifecycle hooks and a local repository.

## [0.4.14] - 2026-11-26
- `/etc/rc.initial` is no longer modified; start-up moved to a native `rc.d` service.

## [0.4.13] - 2026-11-26
- Reliable `pf` enable/disable with state verification and a safe marker file.

## [0.4.12] - 2026-11-26
- Idempotent reconciliation: no restarts or rewrites when nothing changed; interface matching by MAC address.

## [0.4.11] - 2026-11-26
- Persistent event queue with retries and a once-a-minute queue runner.

## [0.4.10] - 2026-11-25
- Snapshot and rollback of the runtime network state when saving the configuration fails.

## [0.4.09] - 2026-11-25
- Shared locking module and serialization of concurrent runs.

## [0.4.08] - 2026-11-25
- Consistent configuration snapshot and integration with the pfSense configuration lock.

## [0.4.07] - 2026-11-25
- Atomic saving of `config.xml`.

## [0.4.06] - 2026-11-25
- Stable handling of the WAN gateway and default route.

## [0.4.05] - 2026-11-25
- Stricter error checks in firewall flag handling and configuration synchronization.

## [0.4.04] - 2026-11-25
- Idempotent WAN `blockpriv`/`blockbogons` handling.

## [0.4.03] - 2026-11-25
- Fixed password handling: no shell or PHP injection, no passwords in process arguments, `bcrypt` length limit.

## [0.4.02] - 2026-11-20
- Initial state of the project.
