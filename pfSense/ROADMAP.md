# pfcontext roadmap

Status of the work on `pfcontext` for pfSense CE 2.9.x (FreeBSD 16 amd64). Work follows [AGENTS.md](AGENTS.md). Released changes: [CHANGELOG.md](CHANGELOG.md).

Statuses: **done** (released), **in progress**, **open** (known, not done), **planned**, **declined** (the owner decided not to do it; kept for reference).

## 1. Current state (2026-12-10)

| Item | State |
| --- | --- |
| Version | `0.5.14` (branch `builds`, pre-release `v0.5.14`); full releases are made from `main`; update this row at every release |
| Automated tests | 633 passed, 0 failed, 0 skipped (`FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh`; Linux, mocked FreeBSD tools) |
| Run on pfSense CE 2.9.2 | by version in [section 5](#5-verification-by-version); the bridges (`BRIDGEn`) have never been created on pfSense and the whole test suite does not run there |
| Not yet checked on pfSense | the open native checks in [section 3](#3-open-work-by-what-blocks-it) |

## 2. Done

| Version | Result | Checked on pfSense |
| --- | --- | --- |
| 0.4.30 | Writing an interface no longer rewrites other `<enable>`/`<descr>` values | yes |
| 0.4.31–0.4.33 | Only `wan`, `lan`, `opt1`–`opt9999` accepted as `TYPE`, an explicit `optN` is reserved; virtual interfaces are not claimed by `spoofmac`; a duplicated role rejects the run before changes; hardcoded version removed; third-party `opt08` handled | no (automated tests; native check open on the current version, see section 3) |
| 0.4.34 | `optN` bound to the NIC MAC; a new NIC takes the lowest free number | yes |
| 0.4.35–0.4.36 | Early boot script `iface-remap.sh`: device names by hardware MAC, removal of assignments of NICs removed while powered off | yes |
| 0.4.37 | Event runs are queued while pfSense boots | yes |
| 0.4.39 | One-time DHCP/DHCPv6 cleanup of a fresh installation | yes |
| 0.4.40 | Web GUI certificate replacement; `SSH_ENABLE` | yes |
| 0.4.41 | SSH host key replacement | partly (`--verify-clone` on one clone, 0.5.04) |
| 0.4.42–0.4.44 | `ResizeZfs` simplified: `zpool online -e` on every pass, recovery without phases | no |
| 0.4.45 | `WAN_IF`/`LAN_IF`; matching by the permanent address `hwaddr` | partly |
| 0.5.01 | `pfcontext-golden-image` | yes (0.5.02, 0.5.04) |
| 0.5.02 | Early network context (`ContextOnly --early`); image without addresses | yes (base case) |
| 0.5.03 | Strict `WAN_IF`/`LAN_IF`; a wrong one is ignored, conflicts are refused | partly |
| 0.5.04 | `--all` empties the logs; `--clean-backups` | yes (one clone) |
| 0.5.05 | `FIRST_BOOT` removed | no (automated tests) |
| 0.5.06 | Stage 1, code part: a bridge member role is not removed by the early script; more virtual interface names; digit check before `eval`; `ce28` target removed; ShellCheck 0 findings | no (automated tests) |
| 0.5.07 | Stage 2, part: batched `xml` calls, cheaper logging, duplicated lookups and lists removed, test maintenance | no: fails on CE 2.9.2 while reading `config.xml`, fixed in 0.5.08 |
| 0.5.08 | Batched reads work with libxml2 2.15; `iface-remap.sh` stops if a module fails to load; upgrade command with `PKG_UPGRADE=true` | partly (upgrade, template and one clone) |
| 0.5.09 | Stage 3: `PF_CONTEXT` (`YES`/`NO`) | partly (builds of the 0.5.09 code, one clone) |
| 0.5.10 | `pkg add -f` over an installed package is no longer a new installation; warnings for installation records that could not be made | partly (released package, one VM) |
| 0.5.11 | Stage 4: `PF_CONTEXT_LOG_LEVEL` | partly (released package, one VM, `OFF`) |
| 0.5.12 | LAN gateway on a VM without WAN (needed before bridges) | partly (released package, one VM; gateway from a temporary context copy) |
| 0.5.13 | Stages 5 and 6: bridges `BRIDGEn` (design, validation, creation at boot and live, golden image) | no (automated tests only); `--all` with a bridge fails on pfSense, fixed in 0.5.14 |
| 0.5.14 | `golden-image --all` removes the bridge records without a multi-line awk `-v` (pfSense awk) | partly (one VM with one NIC; bridges not created) |

## 3. Open work, by what blocks it

A native check is a run on pfSense of code that is implemented and covered by automated tests, unless the item says it is not implemented.

### 3.1 Needs a VM with extra NICs, a clone or a template

- [ ] **Bridges, native check (0.5.13; nothing was run on pfSense):** a bridge at boot with RSTP `YES` and `NO`, live creation (`pfctxBridgeCreate`, the `ifconfig bridgeN` output, `filter_configure()`), the same-name race with a bridge made in the web GUI, a cold boot without a member NIC, `pfcontext-golden-image --all`, whether a context update alone starts a run. Needs two extra NICs in separate isolated networks.
- [ ] **`WAN_IF`/`LAN_IF` (0.4.45, 0.5.03):** explicit values that move one role, Realtek ↔ VirtIO, `ETH50`, the `hwaddr` path with an applied `spoofmac`, a hot-removed adapter.
- [ ] **Early network context (0.5.02):** a clone without the CD-ROM, a DHCP segment, an image configured before 0.5.02. On the 0.5.08 clone `cd0` was readable at the early step (about 1 s) and a second boot changed nothing; the first console menu is correct only if the CD-ROM is readable when the hook runs.
- [ ] **`pfcontext-golden-image` (0.5.01):** the certificate and SSH host keys of two clones compared; a real `--all` on a template that was rebooted once (on a rebooted VM with the package only upgraded, 2026-12-09, `--check` and `--all --dry-run` refused as expected). Not implemented: the `hostid`/Netgate identifier.
- [ ] **LAN gateway without WAN (0.5.12):** a gateway taken from the context disc at boot and on the first start of a clone, a LAN subnet change, adding a WAN later, `pfcontext-golden-image --all`.
- [ ] **MAC matching on clones, images made before 0.5.02 (since 0.4.40):** `ContextOnly` matched the current `ether` address while pfSense applies the saved `spoofmac` at boot; a clone with new MACs kept the image MACs and the context was not applied, with exit code 0 and no warning. Since then: 0.4.45 matches by `hwaddr` first; `ContextOnly` ends with an error when no context MAC matches a host NIC while a `wan` or `lan` role exists (`No context MAC matched host interfaces...`); images made by `pfcontext-golden-image` since 0.5.02 carry no `spoofmac`; clones were checked on pfSense with 0.5.02, 0.5.03, 0.5.04 and 0.5.08. Open: an image made before 0.5.02 with an inherited `spoofmac` (replacing it early at boot is not implemented).
- [ ] **Console assignment prompt (since 0.4.35):** it can still appear if WAN or LAN lost its NIC, the context is unreadable, a removed NIC's role was renamed, or a VLAN, QinQ, LAGG or PPP entry uses an affected device; firewall rules and other references to a removed `optN` stay and apply to the NIC that takes the number later. Replacing a WAN or LAN NIC while the VM is off together with a `WAN_IF`/`LAN_IF` change can stop the boot at the prompt (`iface-remap.sh` does not read these variables). Seen on a real VM (CE 2.9.2, 0.5.04; reproduced on mocks with 0.5.13): the LAN NIC was replaced while `LAN_IF` stayed in the context without its `ETHx_MAC`; `iface-remap.sh` and `ContextOnly --early` left `config.xml` unchanged and pfSense stopped at the prompt. Other combinations are not examined.
- [ ] **Checks added in 0.4.31–0.4.33:** `TYPE` validation, virtual interfaces and `spoofmac`, a duplicated role, a third-party `opt08`: native check on the current version.
- [ ] **`pkg add -f` over an installed package (fixed in 0.5.10):** native check of the replacement on clones of a 0.5.10 image, of a repository upgrade and of an unconfirmed installation. A rollback to 0.5.09 or older still needs `env PKG_UPGRADE=true`; a new installation interrupted after `pkg` registered the package is not resumed.

### 3.2 Needs an action of the owner on the context disc or on a VM

- [ ] **Early script after a pfSense upgrade (since 0.4.35):** persistence of the lines in `/etc/rc.custom_boot_early` is not tested (needs a pfSense upgrade on a test VM). If the lines vanish, the console prompt returns.
- [ ] **`PF_CONTEXT` (0.5.09):** `NO` on a first boot from a template, disk growth under `NO`, an empty drive, a damaged context disc.
- [ ] **`PF_CONTEXT_LOG_LEVEL` (0.5.11):** levels other than `OFF` set by the context, a change of the level on a running VM, the first start of a clone, `pfcontext-golden-image --all`.
- [ ] **`ResizeZfs` (0.4.42–0.4.44):** `zpool online -e` on a full pool, growing the disk online and at boot, `autoexpand`. Seen once: a clone with 0.5.04 grew the pool at its first boot (2.7 to 4.8 GB). Hypothesis (UFS): a partition grown by 1 MiB or more but by less than `growfs` needs may end the first run with `growfs_failed` (transient); the behaviour is kept until it is reproduced on a UFS VM. Seen on ZFS (2026-12-10, CE 2.9.2, 0.5.14, the first boot of a 6 GB VM after `pfcontext-golden-image`): the partition grew by 8152 sectors (about 4 MiB), more than the 1 MiB below which `ResizeZfs` accepts no growth but less than a metaslab, so the pool stayed at 4831838208 bytes and the boot run logged `ERROR` `zpool_size_not_increased` (transient, `RETRY_PENDING`); the queue retry two minutes later found the pool at full size and ended without errors, while `/var/run/pfcontext.boot.state` stayed `PARTIAL` (`resize_failed_context_ok`) until the next boot. The context itself was applied. Likely on the first boot of every clone whose partition ends a few MiB before the end of the disk; not changed yet.
- [ ] **`restartallwan` for an XML-only interface change (`AGENTS.md` §17.3):** `pfctl.sh` requests it whenever the interfaces section differs. Only a change of `<descr>` alone can skip the restart; every other class (address, mask, gateway, MAC, role, enable, a new interface) needs it. Not implemented on purpose: it changes network behaviour, and no check on a real pfSense shows that nothing else reads `descr` (rules, aliases, GUI names) or that the shell session and the default route survive. Do it after a native check (a descr-only change without a restart; `blockpriv`/`blockbogons` through `filter_configure`; early mode with a pending flag), with a test first.

### 3.3 Test infrastructure

- [ ] **Run the whole test suite on pfSense:** the mocks need `python3` and `flock`, which pfSense lacks (install them on a test VM or replace them in the tests). The golden-image suite already runs there; it found the awk defect fixed in 0.5.14. Also open: without `xmlstarlet` 18 cases of `test_pfctl.sh` fail (as on HEAD), and the root branch of `test_golden_image.sh` case 27 is checked only by substituting the condition.

### 3.4 Needs no hardware (code, tests, wording)

- [ ] **Log line of the early step:** when the early context cannot be applied it says "the boot service applies the context"; that does not hold when pfSense stops at the interface assignment prompt first.
- [ ] **Early network context, code items (0.5.02):** the config cache can survive a kill between rename and invalidation (the early step writes no apply intent); the image script prepares physical roles only (an address on a VLAN/bridge role, `system/dnsNgw` and provider alias fields stay); a `config.xml` save between the image preflight and the commit is not re-checked; on a configured VM the early step rewrites the network from the context again after a manual XML change; a password over 72 bytes is rejected later by the boot service; with an empty `defaultgw4` and several inherited gateways the early step does not check the default; no test delivers a signal while the context disc is mounted.
- [ ] **A VM without WAN logs a warning (0.5.12)** about the skipped WAN `blockpriv`/`blockbogons` settings.
- [ ] **Boot state `DEFERRED` after a collision with the queue service (seen once on CE 2.9.2):** the cron queue service and the boot service started in the same second; the queue run processed the boot event, the state file kept `DEFERRED`.
- [ ] **`PF_CONTEXT`, known limits (0.5.09):** `timeout` cannot stop uninterruptible kernel I/O; on FreeBSD a background command of `context.sh` still running at the limit makes the value invalid; `context.sh` runs twice per `ContextOnly` run, once in `iface-remap.sh` and every minute while the `PFCTL=NO` watchdog is active.

### 3.5 Not implemented

- [ ] **Stage 7:** removing a bridge by omitting `BRIDGEn` and changing a running bridge in place. A changed member pair or RSTP of an owned bridge is written to `config.xml` and applies after a reboot.

### 3.6 Declined (decisions of the owner, 2026-12-08)

- [declined] **Route guard in `net-state.sh` (since 0.4.29):** `_pfctx_net_ifconfig_address` treats any change of the default route around `ifconfig` as an error. Reproduced on CE 2.9.2 with 0.5.01 (image WAN `109.248.231.28/24`, context `46.8.79.131/24`): `Default route changed during ifconfig; ownership is unknown`, no gateway step, no `config.xml` write, `RETRY_PENDING`, retried by `queue-runner` after about two minutes; meanwhile no LAN address and no default route. The early step (0.5.02) and an image without addresses avoid it on a cold boot; a live subnet change on a running VM, a late CD-ROM, DHCP-origin routes and images configured before 0.5.02 still hit it. Would need a native check that shows who removes the route and the exact `route delete` selector, and regression cases for a subnet change with a new LAN in one pass, rollback restoring address and route, and a foreign default route.
- [declined] **OPT interfaces on a running VM (read from the code, not reproduced):** hot removal of a NIC deletes `optN` without the description and bridge guards of `iface-remap.sh`, firewall rules that reference it stay; a custom OPT description is reset to `OPTn` when the context has `IP`/`MASK` for that NIC. Would be reproduced in tests first.
- [declined] **A NIC hot-added to a running VM stays unconfigured (seen once with 0.5.04; the planned fix would wait for the new NIC on the context disc).** The behaviour is listed in section 6.

### 3.7 Closed in stages 1 and 2 (details in CHANGELOG and the git history)

- **Stage 2 is done.** Its three open questions (`restartallwan` for an XML-only change, the `ResizeZfs` native check, the UFS growth hypothesis) are in 3.2.
- **Stage 2, fewer processes and reads with the same behaviour:** the baseline is measured with `sh tests/measure_baseline.sh` (external calls for a first run / an unchanged run / one changed interface: 569 / 408 / 498 on 0.5.06; 378 / 256 / 324 on 0.5.07 after batched `xml` calls, cheaper logging, one lookup helper and one list of control variables; 384 / 262 / 330 now). Rejected on purpose: one `ifconfig` read per interface in `pfctx_net_apply_iface` (about 6 %, network core, no native check) and merging the `authorizedkeys` reads in `sync-conf.sh`.
- **Stage 2, test maintenance:** assertions that passed by accident or skipped silently are fixed (one shared `run_case()`/`skip_case()`, a runner contract test, the stateful network mocks in `tests/lib_netmock.sh`, `test_config_concurrency.sh` case 17 without `/proc/locks`); tests for the shared lists added before the change.
- **`growfs` messages:** checked against `sbin/growfs/growfs.c` of the CE 2.9.2 base: "is equal to the current" exits 0, "we are not growing" and "not enough new space" exit 3, so the two suspected defects cannot occur there; checked by source and mocks, not on a UFS system.

## 4. Planned

| # | Stage | Depends on |
| --- | --- | --- |
| 5 | Bridge design and validation (`BRIDGEn`): done in 0.5.13 | 1, 3, 4 |
| 6 | Bridge creation, persistence, recovery: done in 0.5.13 | 5 |
| 7 | Bridge removal and live (in-place) changes of members or RSTP; in 0.5.13 a changed pair or RSTP of an owned bridge is only written to `config.xml` and applies after a reboot | 6 |
| 8 | Integration tests on pfSense and OpenNebula (clean install, DNS change, interruption, hard reset, event bursts, missing ISO; the default gateway during boot) | 1–7 |
| 9 | Alignment of the documentation with the code; check of install, upgrade, rollback and removal (the documentation of stage 10 is written with that stage) | 1–8 |
| 10 | Aliases of network interfaces: the `ETHx_ALIASy_*` variables of OpenNebula (extra IPv4/IPv6 addresses on a NIC) as pfSense IP Alias virtual IPs. Today the context has no variable for them and `pfcontext-golden-image` refuses a template with virtual IPs. Design first: which `ETHx_ALIASy_*` variables are read, how an alias is matched to its NIC (by `ETHx_ALIASy_MAC` or by the parent index), removal of an alias that left the context, the early step, the golden image | 1–8 |

Stage 3 (`PF_CONTEXT`) is done in 0.5.09, stage 4 (`PF_CONTEXT_LOG_LEVEL`) in 0.5.11. Stages 5 and 6 (bridges) are done in 0.5.13 without a pfSense check; stages 7–10 are not implemented, their designs are in the git history of this file.

## 5. Verification by version

Newest first. What a release changed is in [CHANGELOG.md](CHANGELOG.md); this section says what was run and where.

- pfSense CE 2.9.2 with 0.5.14 (one VM with one NIC, the public WAN; installed, prepared with `pfcontext-golden-image`, then started as a clone, 2026-12-10; read-only check): all 23 package files present, `pkg check -s` clean, both lines in `/etc/rc.custom_boot_early`. The early step wrote the WAN address, gateway and DNS from the context; the web GUI certificate was replaced (the image had no SSH host keys to replace); `--verify-clone` passed; five later runs ended with exit code 0 and changed nothing except `SSH_ENABLE` turned on by the context; `--check` refused as expected on a clone. The first boot logged a false `ResizeZfs` error (section 3.2).
- Automated tests on 0.5.14: 633 passed, 0 failed, 0 skipped. They run on Linux with mocked FreeBSD tools; they do not run on pfSense (the mocks need `python3` and `flock`, which pfSense does not have), so the awk defect above was found only by running the suite there.
- pfSense CE 2.9.2, one VM with one NIC (the public WAN), 0.5.13 and then 0.5.14 installed over 0.5.04 with `env PKG_UPGRADE=true pkg-static add -f`: two manual runs, `iface-remap.sh` and `ContextOnly --early` left `config.xml`, the default route and the address unchanged and logged no warnings; after a reboot the boot service completed without errors; `pfcontext-golden-image --check` and `--all --dry-run` ran and refused as expected (the VM is not a template). With a copy of `config.xml` that had a bridge member role on a name taken by another role, `iface-remap.sh` moved WAN to its NIC and the member role to a free name of the same driver, as in the tests. The helper `pfctxBridgeCreate` loaded under `pfSsh.php` and answered `bad_request` and `not_found` without changes; `interface_bridge_configure()` there returns nothing and has the parameters `(&$bridge, $checkmember, $flush)`. The `pfcontext-golden-image` test suite ran on that VM with the 0.5.14 script: 31 passed, 1 skipped (a case that cannot run as root), including the removal of two own bridges.
- **Not checked on pfSense:** creating a bridge (at boot or live), RSTP `YES` and `NO`, the output of `ifconfig bridgeN` that the live check reads, the firewall reload after a live creation, a cold boot without a member NIC, and whether a changed context alone starts a run. All need a VM with two extra NICs. The other test suites have not run on pfSense.
- Automated tests on 0.5.12: 601 passed, 0 failed, 0 skipped.
- The released 0.5.12 package, one VM with pfSense CE 2.9.2 without a `wan` role, upgraded from 0.5.04 with `env PKG_UPGRADE=true pkg-static add -f`. Its context disc passes no LAN gateway, so manual runs used a temporary copy of the context: without a gateway nothing changed; with one, `LANGW` was created and the default route was added; a repeat changed nothing. After a reboot the default route was in place from `LANGW`, the boot service completed, the SSH host key was unchanged and a run with the real context left `config.xml` unchanged. With an earlier build of the same code: a gateway outside the subnet logged a warning and changed nothing; another gateway while a default route existed was written to `config.xml` and the live route stayed. Not checked: a gateway taken from the context disc itself (at boot or on the first start of a clone), a LAN subnet change, adding a WAN later, `pfcontext-golden-image --all`.
- Automated tests on 0.5.11: 591 passed, 0 failed, 0 skipped.
- The released 0.5.11 package, one VM with pfSense CE 2.9.2, upgraded from 0.5.04, context with `PF_CONTEXT_LOG_LEVEL='OFF'`: after a reboot with an emptied log `context.log` stayed empty, `/etc/context.d/loglevel` held `OFF`, the boot service completed and the SSH host keys, certificate and `config.xml` were unchanged; manual runs wrote nothing, with and without a saved level; `env PKG_UPGRADE=true pkg add -f` kept the level file and `pkg delete` removed it. `ERROR`, `WARN`, `INFO` and `DEBUG` were checked by calling the logger directly, not through the context. Not checked: these values set by the context, the first start of a clone, `pfcontext-golden-image --all`, a repository upgrade.
- Automated tests on 0.5.10: 579 passed, 0 failed, 0 skipped.
- The released 0.5.10 package, one VM with pfSense CE 2.9.2, upgraded from 0.5.04: `pkg add` without `-f` and `pkg add -f` replaced nothing; `pkg delete` and `pkg add` recorded the certificate and both SSH host keys (the test records were removed before the reboot); after the reboot the SSH host keys, certificate and `config.xml` were unchanged and there were no errors; the rollback to 0.5.04 with `env PKG_UPGRADE=true` replaced nothing. Not checked on pfSense: the replacement on clones of an image made with 0.5.10, a repository upgrade, an installation whose kind cannot be confirmed.
- Automated tests on 0.5.09: 571 passed, 0 failed, 0 skipped.
- pfSense CE 2.9.2 with builds of the 0.5.09 code (one clone from a 0.5.08 template): with `PF_CONTEXT=NO` a changed context, a manual run and a reboot changed nothing (`config.xml`, host name, SSH host keys, default route, `pf`), the disk expansion step ran (the pool was already at full size); after the change to `YES` the new host name was applied without a reboot. The installed code classified 11 values as expected. Not checked on pfSense: `NO` on a first boot from a template, disk growth under `NO`, an empty drive or a damaged context disc.
- Automated tests on 0.5.08: 552 passed, 0 failed, 0 skipped.
- pfSense CE 2.9.2 with 0.5.08 (one clone, upgraded from 0.5.04): repeated runs changed nothing; a DNS server and the LAN description changed by hand in `config.xml` were restored from the context (the latter with an interface restart); after a reboot there were no errors, the configuration and the SSH host keys stayed.
- pfSense CE 2.9.2 with 0.5.08, template and one clone: after `pfcontext-golden-image --all --clean-backups` the first start wrote the interfaces, gateway and DNS from the context and applied the password and SSH key, without errors or warnings; the web GUI certificate and SSH host keys were replaced (`sshd` served the new keys), `--verify-clone` passed; a repeated run and a second boot changed nothing. The clone got the same LAN address and WAN MAC as the template VM. Not checked: an address or gateway change, a NIC added.
- Automated tests on 0.5.07: 550 passed, 0 failed, 0 skipped; they did not show the failure on pfSense.
- Automated tests on 0.5.06: 534 passed, 0 failed, 0 skipped. 0.5.06 is not checked on pfSense; it differs from 0.5.05 by the bridge-member guard of the early script, the list of virtual interfaces, a digit check of interface indices, the removal of the `ce28` build target and ShellCheck fixes.
- Automated tests on 0.5.05: 533 passed, 0 failed, 0 skipped.
- Automated tests on 0.5.04: 533 passed, 0 failed, 0 skipped. The role conflicts (0.5.03) are verified only by automated tests.
- On pfSense CE 2.9.2 with 0.5.04 (one template prepared with `--all`, one clone, snapshot and console; the flags of the preparation run were not recorded, the backups are removed only by `--clean-backups`): the clone took WAN/LAN addresses, gateway and DNS from the context, replaced the web GUI certificate and created its own SSH host keys; `--verify-clone` passed. The clone held no template revisions in `/cf/conf/backup/` and no log lines from before its start. What stays: the shutdown lines in `system.log`/`auth.log`, the shutdown record of `utx.log`, the manifest, `dhcp.cleanup.done`, the package install date and the pool history.
- On pfSense CE 2.9.2 with 0.5.03 (one clone, snapshot and console): with valid `WAN_IF`/`LAN_IF` nothing changed; a swap of the roles by `ETHx_MAC` after the NIC order changed worked (early step `xml=SAVED`, boot run exit 0, default route through the new WAN NIC, `iface-remap.sh` left `config.xml` unchanged with a warning); `WAN_IF='eth2'` with a valid `LAN_IF` was ignored (`ignored (invalid_wan_if)` in the early step and in the boot run), the roles and addresses stayed, exit 0. Not checked on pfSense: the role conflicts (`ignored_<role>_if_conflict`, `role_nic_conflict`) need a third NIC, a missing `ETHx_MAC`, a wrong `LAN_IF`.
- pfSense CE 2.9.2 with 0.5.02 (one template, two clones, snapshot and console): the template was prepared with `pfcontext-golden-image --all`; a clone with `WAN_IF=ETH2`/`LAN_IF=ETH1` got its roles by `ETHx_MAC` although the image had them swapped, the early step wrote `config.xml`, the boot run found the network unchanged, the console showed the context addresses without Enter, the default route went through the WAN NIC and no `dhclient` ran. `WAN_IF=ETH0` without `ETH0_MAC` was refused safely. Not checked: a clone without the CD-ROM, a second reboot, a DHCP segment, a legacy image with addresses.
- pfSense CE 2.9.2 with 0.4.45 (one VM, snapshot taken): `WAN_IF`/`LAN_IF` equal to the existing roles caused no change and no errors; `WAN_IF='ETH51'` and `LAN_IF='ETH4'` without `ETH4_MAC` were rejected before any change (permanent error), the WAN, LAN, route and `pf` stayed as they were, and the next run after the corrected context was clean. Not verified on pfSense: moving or swapping a role, Realtek ↔ VirtIO, a changed NIC order, `ETH0`/`ETH50` as values, a clone of an image.
- Earlier checks on CE 2.9.2 (0.4.33–0.4.41: upgrades, NIC changes and reboots, DHCP cleanup, `SSH_ENABLE`, certificate replacement, a fresh VM with disk expansion) are listed per version in `pfSense/CHANGELOG.md`.
- Not verified: changing DNS on a configured VM, recovery after interrupting a running operation.
- Covered by automated tests only: `TYPE` validation, shared-MAC virtual interfaces, duplicated roles.

## 6. Known limitations

- Bridges: checking that `bridgeN` does not exist and creating it are not one atomic step; a bridge with the same name made in the web GUI at that moment could be replaced. Removing a bridge by omitting `BRIDGEn` is not implemented; a change of members or RSTP is written to `config.xml` and needs a reboot. A cold boot without the NIC of a member role can still stop at the interface assignment prompt, as for a bridge made by hand.
- LAN gateway without WAN: if the LAN subnet changes without a new gateway and the links to the old, now unreachable `LANGW` cannot be removed (a `config.xml` read or write error), the new address is saved, the links stay and a warning is logged. On a running VM whose default route goes through LAN, the subnet change itself can be refused as for WAN below.
- A VM without a `wan` role logs a warning on a run that the WAN `blockpriv`/`blockbogons` settings were skipped.
- With `PF_CONTEXT_LOG_LEVEL=OFF` errors are not logged either: with a saved `OFF`, an ordinary failure to read the context, also in the early boot step, leaves no line in the log. Written at any level: the warning that the level file could not be saved or removed, and the emergency lines when `modules/lock.sh` cannot be loaded.
- A new log level applies from the run that reads it from the context; lines already written stay.
- A normal run that refuses the `PF_CONTEXT` value leaves a failed event in `/var/run/pfcontext.events/`. It can stay until a later run applies the context or until a reboot; `pfcontext-golden-image --verify-clone` reports it meanwhile.
- The boot state can say `DEFERRED` although the boot run was done: seen once on CE 2.9.2, when the queue service started a run in the same second as the boot service; that run then processed the boot event.
- Removing an OPT NIC from a running VM removes its `optN` assignment without the description and bridge guards of the boot script, and a custom OPT description can be reset to `OPTn` when the context addresses that NIC (read from the code, not reproduced).
- A new installation interrupted after `pkg` registered the package but before its records were made is not resumed: a repeated `pkg add -f` then counts as an upgrade. `pfcontext-golden-image --check` reports the missing records.
- A different `PASSWORD` from the context can be written by the boot service even when a network step was refused (for example by `ignored_<role>_if_conflict` or `role_nic_conflict`); the password is never rolled back.
- A wrong `WAN_IF`/`LAN_IF` is ignored and the role follows `TYPE` or `config.xml`; on an image the roles keep their `<if>`, so a NIC still gets its address from `ETHx_IP`.
- Not covered in the early step: several inherited gateways with an automatic default gateway; the delivery of a signal during the mount has no test.
- **A live change of the WAN subnet can fail the first run (since 0.4.29; reproduced on pfSense CE 2.9.2 with 0.5.01).** If a running VM gets a context with an address in another subnet than its static WAN (or a context arrives after the early boot step), the old default route disappears while the address is replaced; the run treats this as an error, refuses the network change (it undoes its own live steps) and the queue repeats it after about two minutes, with no LAN address and no default route meanwhile. The early boot step and an image without addresses avoid this on a cold boot; the live path still has the defect (ROADMAP).
- A NIC added while the VM was off is configured by the early step if the context is valid and readable at that point; otherwise by the normal run later in the boot.
- A LAN or OPT NIC added to a running VM may stay unreachable until a reboot (reported once, not reproduced; the owner declined a fix that would wait for the new NIC on the context disc, 2026-12-08). A new OPT interface has no firewall rules, as usual in pfSense.
- Before taking a VM image: install the package, run `pfcontext-golden-image --all` (or power off without a reboot), otherwise clones share the renewed certificate and SSH host keys. An upgrade records neither.
- The console assignment prompt can still appear if WAN or LAN lost its NIC, the context cannot be read, a removed NIC's assignment has a custom description, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.
- It is not tested whether `/etc/rc.custom_boot_early` survives a pfSense upgrade.
