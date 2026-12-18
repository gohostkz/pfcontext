# pfcontext roadmap

Status of the work on `pfcontext` for pfSense CE 2.9.x (FreeBSD 16 amd64). Work follows [AGENTS.md](AGENTS.md). Released changes: [CHANGELOG.md](CHANGELOG.md).

Statuses: **done** (released), **in progress**, **open** (known, not done), **planned**, **declined** (the owner decided not to do it; kept for reference).

## 1. Current state (2026-12-17)

| Item | State |
| --- | --- |
| Version | `0.8.5`, full release `v0.8.5` from `main` 2026-12-19 (interface aliases and the `PF_CONTEXT` fix since 0.8.0; 0.8.2: issues #4, #5, #7 and key replacement with `PFCTL=0`; 0.8.3: alias changes live without a reboot; 0.8.4: advice in the log of a refused `WAN_IF`/`LAN_IF` and a line for a removed role; 0.8.5: a line for a renamed role); previous full release: `v0.7.1`. Pre-releases are made from `builds`, full releases from `main`; update this row at every release |
| Automated tests | `builds`: 730 passed, 0 failed, 0 skipped (`FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh`, Linux mocked FreeBSD tools; the same under `tests/emulate_pfsense_path.sh`); on pfSense CE 2.9.2 with 0.8.1: 699 passed, 0 failed, 1 skipped (no `fakeroot`) |
| Run on pfSense CE 2.9.2 | by version in [VERIFICATION.md](VERIFICATION.md); the whole test suite runs there (`tests/README.md`) |
| Issues | #4 (clone with another NIC model) and #5 (`lan` removed with its aliases) fixed and checked on a VM; #7 fixed and checked on a VM; #6 (log advice and removed role) done in 0.8.4; #8 (interface aliases live without a reboot) done in 0.8.3 and checked on a VM |
| Latest code and documentation | SSH host key and GUI certificate replacement on a clone with `PFCTL=0` fixed in `queue-runner.sh`, covered by automated tests and checked on a clone; `CONTEXT.md` rewritten as a compact reference in commit `04b4221` |
| Not yet checked on pfSense | the open native checks in [section 3](#3-open-work-by-what-blocks-it) |

## 2. Done

Changes are in [CHANGELOG.md](CHANGELOG.md); what was run and where is in [VERIFICATION.md](VERIFICATION.md). Stages 1–10 are implemented and released or closed.

**Stage 8 (closed by the owner 2026-12-18):** integration checks on pfSense CE 2.9.2 with OpenNebula, run on one test VM with 0.8.5 ([VERIFICATION.md](VERIFICATION.md)): the package cycle (install, reinstall, rollback, removal), a burst of context updates, a reboot with the default route checked at every step, resets of the VM during a loop of runs and at different stages of the boot, an empty CD-ROM drive on a running VM. Not done: a change of DNS (DNS is fixed in the OpenNebula templates, so the context never changes it); a boot with an empty drive (not reproducible in OpenNebula: the context disc cannot be detached and a reboot puts an ejected disc back); a clean installation on a new VM (not made; the installation of a package over a configured VM and the new installation after `pkg delete` were checked).

**Stage 9 (closed 2026-12-18):** `README.md`, `INSTALL.md` and `CONTEXT.md` were read against the code of 0.8.5 (variables, defaults, paths, commands, log texts, exit codes, links) and against each other; the install, upgrade, rollback and removal steps were run on a VM in stage 8. Wrong statements were corrected (DNS refusals, `ResizeZfs`, hints in the log, rollback leftovers); the description of the install command lives in `INSTALL.md`, `README.md` keeps the short form.

**Stage 10 (done, 0.8.0–0.8.5, marked done by the owner 2026-12-18):** interface aliases `ETHx_ALIASy_*` as pfSense IP Alias virtual IPs, written to `config.xml` and applied at boot (0.8.0), applied live without a reboot (0.8.3, issue #8), with the log advice and the role lines of issue #6 (0.8.4, 0.8.5). Checked on pfSense CE 2.9.2 ([VERIFICATION.md](VERIFICATION.md)); the cases not checked there (an IPv6 alias from the context, an interrupted run, a dynamic main address) stay in §3.1 as open native checks.

## 3. Open work, by what blocks it

A native check is a run on pfSense of code implemented and covered by automated tests, unless the item says it is not implemented.

### 3.1 Needs a VM with extra NICs, a clone or a template

- [ ] **Advice texts (0.8.4, issue #6):** checked on pfSense for `ignored_lan_if_conflict` and the removed-role line; `lan_if_nic_missing` and `duplicate_wan_lan_if` are covered by automated tests only. A removed role with a dynamic or IPv6 address was not checked on pfSense.
- [ ] **Live aliases (0.8.3, issue #8):** an `optN` alias, change of address and mask of a slot, removal of a slot and detaching a NIC with its alias are checked on pfSense (0.8.4, [VERIFICATION.md](VERIFICATION.md)); not checked: an IPv6 alias from the context, an interrupted run and the retry after a failure, a dynamic (DHCP) main address.
- [ ] **Bridges (0.5.13):** open are the same-name race with a WebGUI bridge and cold boot without a member NIC; needs two extra NICs in separate isolated networks.
- [ ] **`WAN_IF`/`LAN_IF` (0.4.45, 0.5.03):** open are `ETH50`, the `hwaddr` path with an applied `spoofmac`, and a hot-removed adapter; explicit moves and Realtek ↔ VirtIO are checked.
- [ ] **Early network context (0.5.02):** a clone without CD-ROM or with a late CD-ROM, a DHCP segment, an image configured before 0.5.02. The first console menu is correct only if the CD-ROM is readable when the early hook runs.
- [ ] **`pfcontext-golden-image` (0.5.01):** compare the certificate and SSH host keys of two clones; real `--all` on a template rebooted once (on a rebooted VM with only an upgraded package, `--check` and `--dry-run` refused as expected). Not implemented: `hostid`/Netgate identifier.
- [ ] **LAN gateway without WAN (0.5.12):** gateway from the context disc at boot and on first start of a clone, LAN subnet change, adding WAN later, golden-image `--all`.
- [ ] **MAC matching on images made before 0.5.02 (since 0.4.40):** old code matched current `ether` while pfSense applies saved `spoofmac`; a clone with new MACs kept image MACs and applied no context (rc 0, no warning). Fixed in 0.4.45/0.5.02 (`hwaddr` first, error when no context MAC matches while `wan`/`lan` exists, images since 0.5.02 carry no `spoofmac`). Open: replacing an inherited `spoofmac` early at boot for an old image.
- [ ] **Checks added in 0.4.31–0.4.33:** a third-party `opt08` in `config.xml` is covered by automated tests only; an invalid `TYPE` (`opt08`) and valid `optN` values are checked on pfSense (0.8.4, [VERIFICATION.md](VERIFICATION.md)).
- [ ] **`pkg add -f` over an installed package (fixed in 0.5.10):** native check on clones of a 0.5.10 image and on a repository upgrade. Rollback to 0.5.09 or older still needs `env PKG_UPGRADE=true`; an interrupted new installation is in section 5.

### 3.2 Needs an action of the owner on the context disc or on a VM

- [ ] **Early script after a pfSense upgrade (since 0.4.35):** whether `/etc/rc.custom_boot_early` lines survive an upgrade is untested; if lost, the console prompt returns.
- [ ] **`PF_CONTEXT` (0.5.09):** checked on 0.7.1. Open: switching `NO` back to `YES`, `NO` on first boot of a clone, boot with an empty drive (not reproducible in OpenNebula); the `CONTEXT` label remained after eject, so the `absent` path was not tested. Disk growth under `NO` needs no separate check (`ResizeZfs` does not read `PF_CONTEXT`).
- [ ] **`ResizeZfs` (0.4.42–0.4.44):** an almost full pool, a gap above the threshold (error and retry), `RECOVERED`, and the UFS hypothesis remain unchecked. Hypothesis: a partition grown by at least 1 MiB but less than `growfs` needs may end the first run with transient `growfs_failed`; kept until reproduced on a UFS VM.
- [ ] **`restartallwan` for an XML-only interface change (`AGENTS.md` §17.3):** `pfctl.sh` requests it whenever the interfaces section differs. Only a description-only change could skip it; other changes (address, mask, gateway, MAC, role, enable, new interface) need it. Not implemented on purpose because it changes network behavior; do it after a native check and with a test first.

### 3.3 Test infrastructure

The whole suite runs on pfSense CE 2.9.2 and under `tests/emulate_pfsense_path.sh` on Linux. Open:

- [x] **Load of the suite on the host (2026-12-18, closed 2026-12-19):** `tests/run.sh` ran one suite per CPU (8 here) and the load average reached 23–26. The default is now half of the CPUs, at least 1 (4 here, load average up to 20, a full normal run 566 s, 731 passed); `PFCTX_TEST_JOBS` overrides it and is described in `tests/README.md`; `tests/test_runner_contract.sh` case 9 checks the calculation. Case 27 of `tests/test_golden_image.sh` failed 1 run in 10 under load: the test opened the copied `sleep` for writing while the child was still in `execve`, so `execve` failed with `ETXTBSY`; it now waits for the process name through `ps` (10 of 10 under the same load). `tests/emulate_pfsense_path.sh` linked the `rm-guard` wrapper of the developer's shell as `rm`, which recursed with the `rm` mock of `tests/test_dns.sh` (thousands of processes); `rm` of the emulation is now the system one, and the script refuses another target.
- [ ] **Unstable case 21 of `tests/test_packaging.sh` (seen once, 2026-12-18, 0.8.3):** "D-20: protection of `pkg.busy` from concurrent `pkg`, waiting for `boot.lock.worker`, state kept after a `pre-deinstall` failure" failed once in the first full run in normal mode (725 passed, 1 failed). The same case passed alone, under `tests/emulate_pfsense_path.sh` and in the repeated full run (726/0/0); the package scripts had not changed since the previous clean run. Cause not found. The case starts background processes (`sleep` copied as `pkg`, a lock holder, mock `devd` and `cron`) and waits for them with polling (`wait_for_process_comm`, `wait_for_file`), so a slow moment of the host is the likely cause. To do: run the case in a loop under load, find the failing step, replace the wait limits with a check of the actual condition. On 2026-12-19 it did not fail in 10 runs under an artificial load of 8 busy processes; left as it is.

### 3.4 Needs no hardware (code, tests, wording)

- [ ] **Early context, code items (0.5.02):** the image script prepares physical roles only (VLAN/bridge addresses, `system/dnsNgw` and provider alias fields stay); a `config.xml` save between preflight and commit is not rechecked; on a configured VM the early step rewrites the network after a manual XML change; a password over 72 bytes is rejected later by the boot service ([CONTEXT.md](CONTEXT.md) §4; not checked early); with empty `defaultgw4` and several inherited gateways early does not check the default; no signal-during-mount test.
- [ ] **`PF_CONTEXT` limits (0.5.09):** `timeout` cannot stop uninterruptible kernel I/O; on FreeBSD a background command of `context.sh` still running at the limit makes the value invalid; `context.sh` is read by each normal run, by the early boot script `iface-remap.sh`, and every minute while the `PFCTL=NO` watchdog triggers a separate normal handling.

### 3.5 Declined (decisions of the owner, 2026-12-08)

- [declined] **Route guard in `net-state.sh` (since 0.4.29):** owner declined a fix; cause, consequences and mitigation are in [section 5](#5-known-limitations). The exact `route delete` selector and a subnet-change regression (new LAN in one pass, address/route rollback, foreign default route) are not checked.
- [declined] **OPT interfaces on a running VM (from code, not reproduced):** hot removal of a NIC deletes `optN` without the description and bridge guards of `iface-remap.sh`, and firewall rules that refer to it stay; a custom OPT description can reset to `OPTn` when the context has `IP`/`MASK` for that NIC.
- [declined] **A NIC hot-added to a running VM stays unconfigured (seen once with 0.5.04):** the fix would wait for the new NIC on the context disc; the behavior is in section 5.

### 3.6 Closed in stages 1, 2 and 7

Stages 1, 2 and 7 are closed; changes are in [CHANGELOG.md](CHANGELOG.md), remaining questions in §3.1–§3.2. `growfs` messages were checked against CE 2.9.2 source and mocks: "is equal to the current" exits 0, "we are not growing" and "not enough new space" exit 3; not checked on UFS.

## 4. Planned

No stage is planned. A full release from `main` is a separate decision of the owner.

## 5. Known limitations

- **Bridge filtering:** an own bridge switches global tunables to the bridge interface (`pfil_bridge=1`, `pfil_member=0`; [CONTEXT.md](CONTEXT.md)); the bridge stays closed by default deny until rules are added there. Rules using the subnet of a bridge without an address are not generated by pfSense. With a foreign bridge or administrator tunables, pfcontext keeps pfSense defaults and warns.
- **Bridge live operations:** checking that `bridgeN` is absent and creating it are not atomic; a same-name WebGUI bridge created at that moment could be replaced. Both-member NIC swap on a running bridge needs reboot (one-NIC swap and RSTP change are live); cold boot without the member NIC can stop at the console prompt.
- **Golden image with bridges:** if `BRIDGEn` was applied on the template, `--all` removes bridge, its role and filtering tunables, but member roles stay and lose `spoofmac`; on a clone they are manual roles and the bridge is not created (`WARN` inconsistent binding). Prepare templates from a freshly installed pfSense without bridges.
- **`PFCTL=YES` with a second interface:** pfSense adds its anti-lockout rule (SSH and WebGUI) to WAN only when `config.xml` holds one interface; with `wan` and an `optN` and no `lan` the rule is absent. With `pf` on and no allow rule on WAN, SSH and the WebGUI on WAN close at the next filter reload, whatever starts it (an interface change, an alias change). Seen on CE 2.9.2 with 0.8.4: access came back after `PFCTL=0`. Workaround: add a pass rule for the management ports on WAN, or keep `PFCTL=NO` while adding interfaces.
- **Role renamed by `ETHx_TYPE` (0.8.5):** the line `Renamed <device>: <old> → <new>` is written once for each role node removed from `config.xml`. In a chain shift of two NICs (`opt1 → opt2` and `opt2 → opt3` together) the second NIC gets only `Updated description on <device> → OPT3`, without a `Renamed` line.
- **Interface aliases:** a live change is skipped on a disabled or absent interface; on an interface with a dynamic main address an old alias that is the first live IPv4 address stays until a reboot or an interface reload; a role's main IPv6 address is not set from context, so an IPv6 alias needs one already in `config.xml`; references are searched by address and `_vip`, while an interface macro reference follows the interface and does not block removal; `wan` keeps aliases when its NIC is removed, while `lan` and `optN` are removed with them ([CONTEXT.md](CONTEXT.md)).
- **Alias conflict with `optN`:** if the context gives a NIC the `ETHx_TYPE=optN` of a role held by an alias on another NIC, the role stays, the wrongly configured NIC gets the next free `optN`, and the holding NIC gets no address change that run unless its own `ETHx_TYPE` is set; only the held role is named. Correct `ETHx_TYPE`.
- **LAN gateway without WAN:** if LAN moves to another subnet without a new gateway and links to an unreachable old `LANGW` cannot be removed (config read/write error), the new address is saved, old links stay and a warning is logged. On a running VM whose default route goes through LAN, the subnet change can be refused.
- **Logging:** `PF_CONTEXT_LOG_LEVEL=OFF` hides errors too, including a context read failure in the early step; always written are the level-file save/remove warning and emergency lines when `modules/lock.sh` cannot load. A new level applies from the run that reads it; old lines stay. A VM without `wan` logs skipped WAN `blockpriv`/`blockbogons` at DEBUG.
- **Refused policy and boot state:** a refused `PF_CONTEXT` leaves a failed event in `/var/run/pfcontext.events/` until a later successful run or reboot (`--verify-clone` reports it). Boot state can say `DEFERRED` (`deferred_to_active_run`) although the context was applied later: written when the boot run exited 75 while disk did not defer, and never updated afterwards (seen once when queue and boot services started in the same second). Check later runs in `/var/log/context.log`.
- **Live WAN subnet change:** it can fail the first run (since 0.4.29; reproduced on CE 2.9.2 with 0.5.01): the old default route disappears during the address change, the run refuses the network change, and the queue retries about two minutes later without LAN address or default route meanwhile. Early step and address-free images avoid it on cold boot; the live path keeps the defect.
- **NIC add/remove on a running VM:** removing an OPT NIC deletes `optN` without the description/bridge guards of the boot script (custom OPT description can reset to `OPTn` when the context addresses that NIC); firewall rules stay. A NIC added while off is configured by early step if context is valid/readable then, otherwise by normal run later. A LAN or OPT NIC added while running may stay unreachable until reboot (reported once, not reproduced; owner declined a fix waiting for the new NIC); a new OPT interface has no firewall rules.
- **Console assignment prompt:** can appear if WAN/LAN lost its NIC, context unreadable, removed NIC role had a custom description, or VLAN/QinQ/LAGG/PPP entry uses an affected device; rules/references of a removed `optN` stay and apply to the next NIC with that number. Replacing WAN/LAN NIC while off together with `WAN_IF`/`LAN_IF` change can stop at prompt. A prepared-image role with no matching NIC on a clone (WAN+LAN template cloned with one NIC) stays on missing device and may prompt.
- **Installation and cleanup:** a new installation interrupted after `pkg` registered the package but before records is not resumed; repeated `pkg add -f` counts as upgrade and `--check` reports missing records. A different `PASSWORD` can be written by the boot service even if a network step was refused; never rolled back. Compare certificate/keys between clones of an image not prepared with `--all`. A rollback to an older package leaves the files that only a newer package had (checked: `/etc/phpshellsessions/pfctxVipApply` of 0.8.3 after a rollback to 0.7.1); they stay unused until the package is upgraded again or removed.
- **Killed context run:** `kill -9` of `ContextOnly` leaves root-only `/tmp` files: empty `pfctx_net.*` and, if killed while preparing config, `pfctx_base.*` with config secrets; on ZFS `/tmp` survives reboot, remove by hand.
- **Early step gaps:** with several inherited gateways and automatic default gateway, early does not check the default; no signal-during-mount test; whether `/etc/rc.custom_boot_early` survives upgrade is untested (§3.2).
