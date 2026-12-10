# pfcontext roadmap

Status of the work on `pfcontext` for pfSense CE 2.9.x (FreeBSD 16 amd64). Work follows [AGENTS.md](AGENTS.md). Released changes: [CHANGELOG.md](CHANGELOG.md).

Statuses: **done** (released), **in progress**, **open** (known, not done), **planned**, **declined** (the owner decided not to do it; kept for reference).

## 1. Current state (2026-12-06)

| Item | State |
| --- | --- |
| Version | `0.5.06` (branch `builds`); update this row when `main` and the release tag are moved (release step) |
| Automated tests | 534 passed, 0 failed, 0 skipped (`FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh`; Linux, mocked FreeBSD tools) |
| Checked on pfSense CE 2.9.2 | 0.4.33–0.4.37 (upgrade, repeated runs, NIC hot add and removal, reboot, device renaming at boot, boot after removing a NIC while powered off); 0.4.39 (DHCP/DHCPv6 cleanup of a fresh installation, `SSH_ENABLE=YES`); 0.4.40 (certificate replacement, `SSH_ENABLE` off and on, NIC hot add as OPT); 0.4.45 (`WAN_IF`/`LAN_IF` equal to the existing roles, rejection of `ETH51` and of an `ETH4` without MAC); 0.5.02 (early network context, address-free image; one template, two clones); 0.5.03 (swap of roles by `ETHx_MAC`, ignored wrong `WAN_IF` format; one clone); 0.5.04 (`--all`, log and backup cleanup, clone network, certificate, `--verify-clone`; one template, one clone) |
| Not checked on a real system | role conflicts of 0.5.03 (`ignored_<role>_if_conflict`, `role_nic_conflict`); ignored missing `ETHx_MAC` and invalid `LAN_IF`; `WAN_IF`/`LAN_IF`: moving one role, Realtek ↔ VirtIO, `ETH50`; the `hwaddr` path with an applied `spoofmac` (0.4.45); served SSH host key fingerprints and a comparison of two clones; disk expansion with the reworked `ResizeZfs` (0.4.42–0.4.44); access through a hot-added NIC; DNS change; `TYPE` validation; shared-MAC virtual interfaces; duplicated roles; recovery after an interrupted operation; 0.5.05 and 0.5.06 (automated tests only) |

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

## 3. In progress and open

### Stage 1: defects and interface stability (code part done in 0.5.06; native checks open)

- [ ] **Native check on the current version of the checks added in 0.4.31–0.4.33:** `TYPE` validation, virtual interfaces and `spoofmac`, a duplicated role, a third-party `opt08`.
- [ ] **Early script after a pfSense upgrade:** persistence of the lines in `/etc/rc.custom_boot_early` is not tested.
- [ ] **Console assignment prompt:** it can still appear if WAN or LAN lost its NIC, the context is unreadable, a removed NIC's role was renamed, or a VLAN, QinQ, LAGG or PPP entry uses an affected device. Firewall rules and other references to a removed `optN` stay and apply to the NIC that takes the number later. Replacing a WAN or LAN NIC while the VM is off together with a `WAN_IF`/`LAN_IF` change can stop the boot at the prompt (`iface-remap.sh` does not read these variables). Seen on a real VM (CE 2.9.2, 0.5.04): the LAN NIC was replaced while `LAN_IF` stayed in the context without its `ETHx_MAC`; `iface-remap.sh` and `ContextOnly --early` left `config.xml` unchanged and pfSense stopped at the prompt. Other combinations are not examined.
- [ ] **MAC matching on clones, images made before 0.5.02 (reproduced on CE 2.9.2 with 0.4.40):** `ContextOnly` matched the current `ether` address while pfSense applies the saved `spoofmac` at boot; a clone with new MACs kept the image MACs, the context was not applied and the run ended with exit code 0 without a warning. Since then: 0.4.45 matches by `hwaddr` first; `ContextOnly` ends with an error when no context MAC matches a host NIC while a `wan` or `lan` role exists (`No context MAC matched host interfaces...`); images made by `pfcontext-golden-image` since 0.5.02 carry no `spoofmac`; clones were checked on pfSense with 0.5.02, 0.5.03 and 0.5.04. Open: an image made before 0.5.02 with an inherited `spoofmac` (replacing it early at boot is not implemented).
- [ ] **`WAN_IF`/`LAN_IF` native check:** open are explicit values that move one role, Realtek ↔ VirtIO, `ETH50`, the `hwaddr` path with an applied `spoofmac`, a hot-removed adapter.
- [declined] **Route guard in `net-state.sh` (since 0.4.29); the owner decided on 2026-12-08 not to fix it:** `_pfctx_net_ifconfig_address` treats any change of the default route around `ifconfig` as an error. Reproduced on CE 2.9.2 with 0.5.01 (image WAN `109.248.231.28/24`, context `46.8.79.131/24`): `Default route changed during ifconfig; ownership is unknown`, no gateway step, no `config.xml` write, `RETRY_PENDING`, retried by `queue-runner` after about two minutes; meanwhile no LAN address and no default route. The early step (0.5.02) and an image without addresses avoid it on a cold boot; a live subnet change on a running VM, a late CD-ROM, DHCP-origin routes and images configured before 0.5.02 still hit it. Needed: a native check on a VM with a static WAN that shows who removes the route and the exact `route delete` selector; regression cases for a subnet change with a new LAN in one pass, rollback restoring address and route, and a foreign default route.
- [ ] **Early network context, open items:** the config cache can survive a kill between rename and invalidation (the early step writes no apply intent); the image script prepares physical roles only (an address on a VLAN/bridge role, `system/dnsNgw` and provider alias fields stay); a `config.xml` save between the image preflight and the commit is not re-checked; on a configured VM the early step rewrites the network from the context again after a manual XML change; a password over 72 bytes is rejected later by the boot service; with an empty `defaultgw4` and several inherited gateways the early step does not check the default; no test delivers a signal while the context disc is mounted.
- [ ] **Early network context, native check:** open are a clone without the CD-ROM, a second boot, a DHCP segment, an image configured before 0.5.02. The timing of the early step and whether `cd0` is readable at that point are not measured. The first console menu is correct only if the CD-ROM is readable when the hook runs.
- [ ] **`pfcontext-golden-image`, native check:** open are the comparison of the certificate and SSH host keys of two clones and the fingerprints served by `sshd`, and a real `--all` on a template that was rebooted once (on a rebooted VM with the package only upgraded, 2026-12-09, `--check` and `--all --dry-run` refused it as expected). Not implemented: the `hostid`/Netgate identifier.

### Stage 2: optimization and test maintenance (in progress)

Goal: fewer processes, reads and `xml` calls with equivalent behaviour. Acceptance: `ContextOnly` remains one file, no safety check weakened, tests without weaker assertions, a before/after table.

- [ ] Measure the baseline (first run, unchanged run, one changed interface): context and XML reads, processes, `xml` calls, `config.xml` writes, service restarts.
- [ ] **O1:** one helper for `ETHx_*`/`ETHERNETx_*` parsing (gateway, DNS, rerun cleanup).
- [ ] **O2:** batch `xml ed`/`xml sel` calls per interface.
- [ ] **O3:** one list of protected control variables instead of the duplicated save/restore blocks.
- [ ] Remove repeated reads, excess nesting and temporary states.
- [ ] Whether every XML-only interface change needs `restartallwan` (`pfctl.sh` requests it whenever the interfaces section differs; `AGENTS.md` §17.3).
- [ ] Test maintenance: assertions that pass by accident or skip silently.
- [ ] **`ResizeZfs` native check (0.4.42–0.4.44):** `zpool online -e` on a full pool, growing the disk online and at boot, `autoexpand`.
- [ ] **`growfs` messages:** after a failed `growfs -y` without partition growth "is equal to the current" is reported as `growfs_failed`; after a successful run "we are not growing" is not treated as "already full"; the FreeBSD 16 messages are not confirmed.

## 4. Planned

| # | Stage | Depends on |
| --- | --- | --- |
| 3 | Execution policy: `PF_CONTEXT` (`Enable`/`Disable`) | 1 |
| 4 | Log level `PF_CONTEXT_LOG_LEVEL` | 3 |
| 5 | Bridge design and validation (`BRIDGEn`) | 1, 3, 4 |
| 6 | Bridge creation, persistence, recovery | 5 |
| 7 | Bridge membership changes and removal | 6 |
| 8 | Integration tests on pfSense and OpenNebula (clean install, DNS change, interruption, hard reset, event bursts, missing ISO; the default gateway during boot) | 1–7 |
| 9 | Alignment of the documentation with the code; check of install, upgrade, rollback and removal (the documentation of stage 10 is written with that stage) | 1–8 |
| 10 | Aliases of network interfaces: the `ETHx_ALIASy_*` variables of OpenNebula (extra IPv4/IPv6 addresses on a NIC) as pfSense IP Alias virtual IPs. Today the context has no variable for them and `pfcontext-golden-image` refuses a template with virtual IPs. Design first: which `ETHx_ALIASy_*` variables are read, how an alias is matched to its NIC (by `ETHx_ALIASy_MAC` or by the parent index), removal of an alias that left the context, the early step, the golden image | 1–8 |

None of stages 3–10 is implemented; their designs are in the git history of this file.

## 5. Verification by version

Newest first. What a release changed is in [CHANGELOG.md](CHANGELOG.md); this section says what was run and where.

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

- A different `PASSWORD` from the context can be written by the boot service even when a network step was refused (for example by `ignored_<role>_if_conflict` or `role_nic_conflict`); the password is never rolled back.
- A wrong `WAN_IF`/`LAN_IF` is ignored and the role follows `TYPE` or `config.xml`; on an image the roles keep their `<if>`, so a NIC still gets its address from `ETHx_IP`.
- Not covered in the early step: several inherited gateways with an automatic default gateway; the delivery of a signal during the mount has no test.
- **A live change of the WAN subnet can fail the first run (since 0.4.29; reproduced on pfSense CE 2.9.2 with 0.5.01).** If a running VM gets a context with an address in another subnet than its static WAN (or a context arrives after the early boot step), the old default route disappears while the address is replaced; the run treats this as an error, refuses the network change (it undoes its own live steps) and the queue repeats it after about two minutes, with no LAN address and no default route meanwhile. The early boot step and an image without addresses avoid this on a cold boot; the live path still has the defect (ROADMAP).
- A NIC added while the VM was off is configured by the early step if the context is valid and readable at that point; otherwise by the normal run later in the boot.
- A LAN or OPT NIC added to a running VM may stay unreachable until a reboot (reported once, not reproduced; the owner declined a fix that would wait for the new NIC on the context disc, 2026-12-08). A new OPT interface has no firewall rules, as usual in pfSense.
- Before taking a VM image: install the package, run `pfcontext-golden-image --all` (or power off without a reboot), otherwise clones share the renewed certificate and SSH host keys. An upgrade records neither.
- The console assignment prompt can still appear if WAN or LAN lost its NIC, the context cannot be read, a removed NIC's assignment has a custom description, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.
- It is not tested whether `/etc/rc.custom_boot_early` survives a pfSense upgrade.
