# pfcontext roadmap

Plan for developing and stabilizing `pfcontext` for pfSense CE 2.9.x (FreeBSD 16 amd64). CE 2.8.x support ended on 2026-11-30. Work follows [AGENTS.md](AGENTS.md): small verifiable stages, with defect fixes and refactoring kept apart. Released changes are listed in [CHANGELOG.md](CHANGELOG.md).

## 1. Current state (2026-12-05)

| Item | State |
| --- | --- |
| Version | `0.5.04`, release, branches `main` and `builds` |
| Automated tests | `FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh`: 533 passed, 0 failed, 0 skipped (Linux, mocked FreeBSD tools) |
| Checked on pfSense CE 2.9.2 | 0.4.33–0.4.37: upgrade, repeated runs, interface write without touching other XML nodes, NIC hot add and removal, filling a freed `optN`, reboot, device renaming at boot, boot after removing a NIC while powered off; 0.4.39: DHCP/DHCPv6 cleanup of a fresh installation, `SSH_ENABLE=YES`; 0.4.40: certificate replacement after a fresh installation, power-off and start, disabling and enabling SSH, NIC hot add as OPT; 0.4.45: `WAN_IF`/`LAN_IF` equal to the existing roles (no change), rejection of `ETH51` and of an `ETH4` without MAC (nothing changed), recovery after both; 0.5.02: early network context and the address-free image (one template, two clones); 0.5.03: swap of roles by `ETHx_MAC` after a changed NIC order and an ignored wrong `WAN_IF` format (one clone); 0.5.04: template prepared with `--all` (other flags not recorded), one clone: log and backup cleanup, clone network, certificate and `--verify-clone` (see `INSTALL.md`, golden image) |
| Not checked on a real system | the role conflicts of 0.5.03 (`ignored_<role>_if_conflict`, `role_nic_conflict`; automated tests only), the ignoring of a missing `ETHx_MAC` and of an invalid `LAN_IF` of 0.5.03 (the ignored `WAN_IF` format and the swap of roles by MAC passed natively with 0.5.03), `WAN_IF`/`LAN_IF`: moving one role to another NIC, Realtek ↔ VirtIO, `ETH50`, the `hwaddr` path with an applied `spoofmac` (0.4.45), served SSH host key fingerprints and a comparison of two clones (0.4.41; the replacement itself passed `--verify-clone` on one clone with 0.5.04), disk expansion with the reworked `ResizeZfs` (0.4.42–0.4.44), access through a hot-added NIC, DNS change, `TYPE` validation, shared-MAC virtual interfaces, duplicated roles, recovery after an interrupted operation |
| Static analysis (0.4.44) | `shellcheck -s sh` on `build-package.sh`, `ContextOnly`, `modules/*`, `pkg/*` and `rc.d/pfcontext.sh` (18 files): 27 findings (see `CODE-9`) |

## 2. Principles

1. `ContextOnly` stays a single file. Simplification happens inside it and by reusing modules.
2. Safety checks (locks, `config.xml` generation, concurrent changes, partial failures, symlinks, recovery) are removed only with proof that they are redundant.
3. Use existing project helpers, POSIX `/bin/sh`, FreeBSD tools, `xmlstarlet` and native pfSense/PHP APIs. A new dependency needs a justification.
4. Optimizations record measured before/after numbers; no estimated figures.
5. Before designing changes that touch FreeBSD, `pkg(8)`, pfSense or external APIs, check current documentation (MCP Context7) and reference sources of the target pfSense version; follow `AGENTS.md` §15, §18 and §19. If a tool is unavailable, say so in the verification log.
6. Contracts C1–C3 and open decisions need approval before the corresponding stage.
7. Commits, tags and publication happen only on explicit request.

**Definition of done for every implementation stage:** a regression test that fails before the change and passes after it; `sh -n`, `dash -n`, ShellCheck, `php -l` (prepend `<?php` to playback scripts); code review; full test run with 0 failed and 0 skipped; `VERSION` raised by `0.0.01`; `CHANGELOG.md` and user documentation updated; the CE 2.9.x package and repository built with verified `SHA256SUMS`, and `packages/` updated.

## 3. Stages

| # | Stage | Priority | Depends on | Status |
| --- | --- | --- | --- | --- |
| 0 | Baseline and draft contracts | P0 | – | done |
| 1 | Confirmed defects and interface stability | P0 | 0 | in progress |
| 2 | Optimization, duplication, test maintenance | P2 | 1 | in progress |
| 3 | Execution policy and `PF_CONTEXT` (C1) | P1 | 1; D1, D2, D4 | planned |
| 4 | Log level `PF_CONTEXT_LOG_LEVEL` (C2) | P1 | 3; D3 | planned |
| 5 | Bridge design and validation (C3) | P1 | 1, 3, 4; D6, D8 | planned |
| 6 | Bridge creation, persistence, recovery | P1 | 5 | planned |
| 7 | Bridge membership changes and removal | P1 | 6 | planned |
| 8 | Integration tests on pfSense and OpenNebula | P1 | incremental after 1–7 | planned |
| 9 | Final documentation and release | P1 | 1–8 | planned |

## 4. Stage 1: defects and interface stability

| Sub-stage | Result | Version | Native check |
| --- | --- | --- | --- |
| 1.1 | Writing an interface no longer rewrites other `<enable>`/`<descr>` values; `<enable/>` is written directly | 0.4.30 | CE 2.9.2 passed |
| 1.2 | Only `wan`, `lan`, `opt1`–`opt9999` accepted; explicit `optN` reserved; other values warn and get a free role (D5) | 0.4.31 | not done |
| 1.3 | Virtual interfaces are not claimed by `spoofmac`; a duplicated role rejects the run before changes | 0.4.32 | not done |
| 1.4 | Hardcoded `0.4.20` removed; comments and `AGENTS.md` cleaned; third-party `opt08` handled (the remaining `CODE-8` and `CODE-9` are listed below) | 0.4.33 | not done |
| 1.5 | `optN` bound to the NIC MAC; a new NIC takes the lowest free number; explicit `TYPE` wins | 0.4.34 | CE 2.9.2 passed |
| 1.6 | Early boot script fixes device names by hardware MAC and drops assignments of NICs removed while powered off | 0.4.35–0.4.36 | CE 2.9.2 passed (hot removal, driver change, powered-off removal and replacement); accepted 2026-11-30 |

### Why 1.6 runs before pfSense starts

`rc.bootup` starts `devd` (which triggers `ContextOnly`) and then reads `config.xml`, so a normal run corrects names too late and pfSense opens the console assignment prompt. `/etc/rc.custom_boot_early` runs before both. A role is removed only if it is `optN` with the default `OPTn` description and its `spoofmac` is found neither on a NIC nor in the context disk (`/dev/cd0`), which must describe at least one present NIC.

### Open items of stage 1

- [ ] **1.6 bridge references (P1, before stage 6):** removal does not check `bridges/bridged/members`, which refers to logical `optN` names; a removed role leaves a dangling member.
- [ ] **1.6 follow-up verification:** persistence of the hook file across a pfSense upgrade.
- [x] **Overlapping subnets (`0.4.37` passed on CE 2.9.2, including the first boot and reboot of a new VM):** on CE 2.9.2, replacing a NIC with one in the LAN subnet moved the connected route to the new OPT interface and cut LAN access while `pf` was enabled. Likely cause: an event run reconfigured NICs while `rc.bootup` was still setting them up from the previously read `config.xml`. `0.4.37` queues event runs while `/var/run/booting` exists and warns about overlapping subnets. The same replacement on the stand kept the route on LAN and access working. First reboot after a clean installation with unchanged addresses also passed. Two interfaces in one subnet remain an invalid design.
- [ ] **1.6 known limits (decide whether to keep):** the prompt can still appear if WAN or LAN lost its NIC, the context is unreadable, a removed NIC's role was renamed, or a VLAN, QinQ, LAGG or PPP entry uses an affected device. Firewall rules and other references to a removed `optN` stay and apply to the NIC that takes the number later.
- [ ] **MAC matching (reproduced on CE 2.9.2 with 0.4.40 on 2026-12-01):** `ContextOnly` matches on the current `ether` address, while pfSense applies the saved `spoofmac` at boot. A clone with new MACs kept the image MACs and addresses on WAN and LAN, the context was not applied to them and the run ended with exit code 0 without a warning; a NIC added in addition was configured. `0.4.45` matches by `hwaddr` first and sets the active `ether` to the context MAC (automated tests only, to be checked on a clone). Still planned: replace an inherited `spoofmac` early at boot, warn when nothing matches. The early script already prefers `hwaddr`.
- [ ] **`WAN_IF`/`LAN_IF` (0.4.45, native check):** on CE 2.9.2 with a snapshot: done on 2026-12-03 (CE 2.9.2, one VM, snapshot taken): `WAN_IF`/`LAN_IF` equal to the existing roles (no change, no errors), `WAN_IF='ETH51'` and `LAN_IF='ETH4'` without `ETH4_MAC` (rejected before any change as a permanent error, access kept), and recovery after both once the context was corrected. Later checks: swapping roles by `ETHx_MAC` after a changed NIC order and clones of an image passed with 0.5.02–0.5.04 (see the verification log). Still open: explicit values that move one role, Realtek ↔ VirtIO, `ETH50`, the `hwaddr` path with an applied `spoofmac`, a hot-removed adapter. Known limit: replacing a WAN or LAN NIC while the VM is off together with a `WAN_IF`/`LAN_IF` change can stop the boot at the assignment prompt (`iface-remap.sh` does not read these variables; same as without them).
- [ ] **Route guard in `net-state.sh` (P1, since 0.4.29, deferred from 0.5.02 by decision):** `_pfctx_net_ifconfig_address` treats any change of the default route around `ifconfig` as an error. Reproduced on CE 2.9.2 on 2026-12-03 (0.5.01, clone of an image with WAN `109.248.231.28/24` and a context with `46.8.79.131/24`): `Default route changed during ifconfig; ownership is unknown` and `ifconfig failed setting ...`, `Total interfaces configured: 0`, no gateway step, no `config.xml` write, `RETRY_PENDING`, retried by `queue-runner` after about two minutes (60 s back-off plus the cron tick); meanwhile no LAN address and no default route (the rollback restores the old address, not the route, because no `ROUTE` record exists yet). The console was not stale: the first menu at `Bootup complete` showed the true state. The early boot step (0.5.02) and an image without addresses avoid it on a cold boot; a live subnet change on a running VM, a late CD-ROM, DHCP-origin routes and older images configured before 0.5.02 still hit it. Reviews disagreed on the fix. One: accept the vanished route when `ifconfig` returned 0, the route ran through this interface, is empty afterwards and the old gateway is outside the remaining subnets, journal `ROUTE|<old>|`, and add the new address as an alias before removing the old one. Other: ownership of the removal cannot be proven that way (a later re-add could restore a route someone removed on purpose), the gateway step then adds a second `ROUTE|old|new` record, and a controlled removal of the old default by the script itself needs a route selector that is not proven on FreeBSD 16; no widening to DHCP. Needed first: a native check on a VM with a static WAN that shows who removes the route and the exact `route delete` selector; then the regression cases: a subnet change plus a new LAN in one pass, rollback restoring address and route, and a foreign default route still refusing.
- [ ] **Early network context (0.5.02, open review items):** the config cache can survive a kill between rename and invalidation (early writes no apply intent); a VLAN/bridge role with an address, `system/dnsNgw` and provider alias fields are not cleaned by the image script (it prepares physical roles only); a `config.xml` save between the image preflight and the commit is not re-checked; on a configured VM the early step rewrites the network from the context again after a manual XML change (a WAN set to DHCP/PPPoE by hand returns to the static context); a password over 72 bytes is rejected later by the boot service; with an empty `defaultgw4` (Automatic) and several inherited gateways pfSense picks the default and the early step does not check it; there is no test that delivers a signal while the context disc is mounted.
- [ ] **Early network context (0.5.02, native check; the base case passed, open: a clone without the CD-ROM, a second boot, a DHCP segment, a legacy image):** on a separate CE 2.9.2 template VM with a snapshot and a console: `pfcontext-golden-image --all`, deploy a clone with `WAN_IF`/`LAN_IF`; confirm that the first console menu shows the context WAN and LAN without Enter, that `context.log` shows `SRC:early-boot` (config written) and then `SRC:boot` with the network unchanged and no `restartallwan`, that there is no `dhclient`, no `No default gateway found` and no interface assignment prompt; also a clone without the CD-ROM (boots without addresses, no 60 s wait, the context applies after attaching it) and a second boot. Timing of the early step and whether `cd0` is readable at that point are not measured. Known limits: the first menu is correct only if the CD-ROM is readable when the hook runs; the early step writes the host name and DNS servers of the context but not the password, SSH or `SSH_ENABLE`; it does not rename or create `optN` beyond what the context plan does.
- [ ] **`pfcontext-golden-image` (0.5.01, native check):** on a separate CE 2.9.2 template VM with a snapshot and a console: fresh installation, `--check`, `--dry-run`, `--all`; take the image; deploy two clones; check the login with and without `PASSWORD`, `--verify-clone`, and that the certificate and SSH host keys differ between the template and both clones. Also boot the template once and confirm that `--check` and `--all` then refuse it. Checked natively with 0.5.02 (one template, two clones: `--all`, the address-free image, the clone start). `--verify-clone` and the log and backup cleanup passed with 0.5.04 on one clone. Still open: the comparison of the certificate and SSH host keys of two clones and the fingerprints served by `sshd`. Not part of the first version: `hostid`/Netgate identifier and a `spoofmac` option (the inherited `spoofmac` of clones is a package fix, see MAC matching).
- [ ] **`eval` in context lookups:** the new `WAN_IF`/`LAN_IF` code has none; `get_ctx_var`, the gateway block of `ContextOnly` and `pfctx_dns_collect` still use it with a numeric-only index. Replace only on request.
- [ ] **Virtual interface list (to verify):** `pfctx_net_is_virtual_iface` does not include `pppoe`, `ppp`, `l2tp`, `pptp`, `vxlan`, `epair` or `*_wlan`.
- [ ] **CODE-8:** `pkg-post-install` recognizes one legacy `@reboot` form; another one is reported but no sample is available. Not blocking: builds 0.4.02–0.4.26 have no customer installations.
- [ ] **CODE-9:** triage 27 ShellCheck findings as of 0.4.44 (`SC2317` 9, `SC2016` 8, `SC2329` 4, `SC2015` 3, `SC2012`, `SC2086`, `SC2129` 1 each; 14 files) and justify every suppression. When `ContextOnly` is checked on its own, `SC2154` on `_cc_src_hash` appears: it is expected, `sync-conf.sh` sets it. The count depends on the set of files and options; record the command next to the number.
- [ ] Native checks for 1.2, 1.3 and 1.4.

- [x] **`SSH_ENABLE` (native check):** the DHCP/DHCPv6 cleanup (0.4.39, fresh installation), enabling SSH (0.4.39) and disabling and enabling it (0.4.40, by the log) passed on CE 2.9.2.

- [x] **Access after hot-adding a NIC (accepted as done on 2026-12-01, no code change):** on CE 2.9.2 with 0.4.40 a hot-added NIC became OPT1 and LAN access was kept. Access through the new NIC was not confirmed: it shared the LAN subnet and had no firewall rules. Reopen if a LAN NIC in its own subnet stays blocked until reboot (earlier report: `restartallwan` restarts only gateway interfaces).
- [ ] **Images (`0.4.41`, native check):** the certificate replacement passed on CE 2.9.2, including a clone, and the SSH host key replacement passed `--verify-clone` on one clone (0.5.04); verify the SSH host key fingerprints served by `sshd` and compare two clones of one image.

## 5. Stage 2: optimization and test maintenance

Goal: fewer processes, reads and `xml` calls with equivalent behaviour.

- [ ] Measure the baseline (first run, unchanged run, one changed interface): context and XML reads, processes, `xml` calls, `config.xml` writes, service restarts. Measure again afterwards.
- [ ] **O1:** one helper for `ETHx_*`/`ETHERNETx_*` parsing (gateway, DNS, rerun cleanup).
- [ ] **O2:** batch `xml ed`/`xml sel` calls per interface.
- [ ] **O3:** one list of protected control variables instead of the duplicated save/restore blocks.
- [ ] Remove repeated reads, excess nesting and temporary states; merge error and cleanup handlers only after proving equivalence.
- [ ] Evaluate replacing custom mechanisms with standard tools or pfSense APIs (including per-message work in `pfctx_log`); record contract differences, compatibility and the way to verify each replacement.
- [ ] Review whether every XML-only interface change needs `restartallwan` (`pfctl.sh` requests it whenever the interfaces section differs; `AGENTS.md` §17.3).
- [ ] Test maintenance: fix assertions that pass by accident or skip silently, align `tests/README.md` with the suites, and retire checks of removed behaviour together with the code they cover.

- [x] **`ResizeZfs` simplification (0.4.42, ahead of the stage on request):** 45 failure blocks, 3 deferrals, phase lists, "nothing to grow" reporting, queue acknowledgement/failure handling and label resolution. Before/after: code lines 1114 → 1082, all lines 1337 → 1340, bytes 60633 → 58505, functions 19 → 27, ShellCheck 1 → 0; label resolution runs one `awk` instead of up to two plus two `sed` per hop and reads `glabel` once.
- [x] **`ResizeZfs` recovery model (0.4.43, on request):** phases, target tracking and repeat passes removed; `zpool online -e` runs on every pass. File 1340 → 1058 lines (0.4.43: 843 code lines, 45 998 bytes, 22 functions, nesting depth 6; 0.4.44: 1073 lines, 851 code lines, 47 019 bytes, 22 functions). The loss of the repeat after an interruption was reduced in 0.4.44.
- [x] **Resumed run after an interruption (0.4.44, on review):** one short repeat of `zpool online -e` when resuming; every retried run counts as resumed; a pool smaller than its partition by more than max(1 GiB, 1/32 of the partition) is retried through the queue instead of reported as unchanged (a full pool trails its partition by up to one metaslab, 512 MiB on vdevs below ~100 GiB). Removed the unused `phase`/`target` fields of the queue records and `PFCTX_RESIZE_MAX_RERUNS` in tests; comments of rewritten tests corrected.
- [ ] **`ResizeZfs` native check (0.4.44):** on CE 2.9.2 with a snapshot: `zpool online -e` on a full pool succeeds and changes nothing; grow the disk online and at boot; read `autoexpand`.
- [ ] **`growfs` message patterns (decide):** after a failed `growfs -y` without partition growth, "is equal to the current" is reported as `growfs_failed`; after a successful run, "we are not growing" is not treated as "already full". Confirm the FreeBSD 16 messages before changing either.

Acceptance: `ContextOnly` remains one file; no safety check weakened; tests pass without weaker assertions; before/after table recorded.

## 6. Draft contracts

### C1. `PF_CONTEXT` (disable management from the context)

**Values** (case-insensitive, trimmed): absent, empty or `Enable` – enabled; `Disable` – no new management actions; anything else – `ERROR`, no changes, exit code 1.

**While disabled**, nothing changes in: interfaces/IP/roles/bridges and `config.xml`; DNS; gateways and routes; `pf` (`ContextOnly` and `pfctl_off` leave the current state, SSH and WebGUI as they are); passwords; SSH keys; disk expansion (`ResizeZfs`, at boot and on `GEOM SIZECHANGE`). The early boot script is an entry point too and must not modify `config.xml`.

`PF_CONTEXT` controls `pfcontext` itself; `PFCTL` controls `pf` and applies only when management is enabled. So with `Disable`, `pfctl_off` no longer re-disables `pf` after pfSense reloads rules.

**Policy evaluation**

- Only `ContextOnly`, under the run lock, mounts the ISO and evaluates the policy before claiming events, copying `config.xml`, dropping `config.cache` or changing anything.
- The policy is stored atomically in `/etc/context.d/policy` (`0600 root:wheel`, because `context_hash` derives from a file that may contain secrets): `context=enabled|disabled|invalid`, `log_level`, `context_hash` (existing `pfctx_file_hash`). It survives reboot, upgrade and removal.
- Success creates the volatile marker `/var/run/pfcontext.policy.verified`. The policy is current only if both files exist (symlinks refused). `/var/run` is cleared at boot; no `boot_id` is used because it is constant on FreeBSD.
- `rc.d/pfcontext.sh` always runs the policy check before `ResizeZfs`. The `CONTEXT` devd rule removes the marker before running `ContextOnly`. Other entry points read the stored policy and never mount the ISO.
- Without the marker (context device present), `ResizeZfs` queues `resize.*` (no `GEOM SIZECHANGE` is lost) and requests the check; `pfctl_off` and `queue-runner.sh` do not bypass it. Without device and policy, D1 applies.
- Unreadable context: no marker (fail-closed); the check goes to the `retry.*` queue with the existing backoff, driven by `queue-runner.sh`, then to `failed.*` until a new CD-ROM event or a manual run. Verify that `pfctx_event_transition_retry` creates the record without claimed events. A stored policy is never overwritten by a failed read.
- `invalid`: store it with `context_hash`, log once, exit 1; background entry points do nothing and stay silent until the hash changes or a manual run.
- A running resize or atomic write is never interrupted. `Disable`/`invalid` keep all pending queues, markers (`apply.pending`, `dns.pending`, `net.pid`, `pfctlcontext.pid`) and recovery snapshots. `Disable` exits 0, creates no retries and logs only state changes.
- Re-enabling in the same boot updates the policy, runs one resize check and processes the deferred work.

### C2. `PF_CONTEXT_LOG_LEVEL`

- Values: `OFF`, `ERROR`, `WARN`, `INFO` (default), `DEBUG`. A valid value wins; if absent, `PFCTX_LOG_DEBUG=1` means `DEBUG`. Unknown values: D3.
- Filter at the start of `pfctx_log`, before `date`, text processing, sanitizing or opening the log. Store the level in the policy file, export it and protect it from `context.sh`.
- Keep the log format, secret redaction and rotation. Context contents, passwords, hashes and private keys are never logged.
- `OFF` must produce zero bytes in `context.log` from the first run, including concurrent and helper entry points and the early boot script: buffer early messages, and while a context device exists and the level is unknown, write nothing. Without a context device and policy, use `INFO`.
- The direct `>> "$LOG"` writes used when `lock.sh` cannot be loaded follow the same rule. Exit codes keep their meaning; only a fatal initialization error may print one fixed line to `stderr`.

### C3. Bridges (`BRIDGEn`)

- Syntax: `BRIDGE1="eth0,eth1"`, any number `n >= 1` without leading zeros. `ethX` is context index `X`, resolved by MAC to one physical NIC and its assignment; interface order is never an identifier.
- Validate everything before any change: syntax, at least two members (D6), one MAC and one NIC per member, no duplicates or overlap, no membership in another bridge or LAGG, not a VLAN parent, no IP/gateway/DHCP/VIP/route/`blockpriv`/`blockbogons` conflicts, equal MTU, no loss of management access.
- First profile: dedicated L2 bridge. No automatic move of IP settings; members enabled without L3; STP off; global `pfil_member`/`pfil_bridge` unchanged; no permissive rules.
- The bridge gets an `optN` with description `PFCTX_BRIDGE<n>` (letters, digits and `_`, at most 22 characters; CE 2.8.0 sources show that other characters are stripped, confirm on 2.9.x), allocated after all physical, explicit and user roles. The marker format in `bridges/bridged` is confirmed in stage 5. Bridges without the marker are never changed.
- Save members, assignment and `bridges/bridged` through the existing atomic path with the generation check. Apply with `interface_bridge_configure()` only when the target differs (it recreates the bridge and silently skips unassigned members), then verify membership with `ifconfig`.
- An absent or empty `BRIDGEn` does not delete a bridge. Recovery (stage 6) extends the snapshot and write-ahead journal with bridge membership.

## 7. Stages 3–9

### 3. Execution policy and `PF_CONTEXT`

- [ ] Policy file and marker in `lock.sh`; early evaluation and a check-only mode in `ContextOnly`; add `PF_CONTEXT` to the rerun `unset` list.
- [ ] Wire all entry points (devd, cron, boot service, early boot script) as in C1.
- [ ] Document `PF_CONTEXT` versus `PFCTL`.
- [ ] New suite `test_policy_disable.sh`: all protected areas, devd/cron races, ISO change online and while powered off, unreadable ISO, `invalid`, re-enable without reboot, operation already running.

Acceptance: no entry point can bypass `Disable`; management access is never lost; pending work resumes after re-enabling.

### 4. Log level

- [ ] Parsing, storage, early filtering, buffering and the fallback writes as in C2; add the variable to the rerun `unset` list.
- [ ] Tests for all levels, compatibility, invalid values, `OFF` from the first run, secrets and absence of work for filtered messages.

### 5. Bridge design and validation

- [ ] Confirm the pfSense contract on CE 2.9.x: `bridges/bridged`, `interface_bridge_configure()`, WebGUI validation, `pfil` sysctls (Q9).
- [ ] Check on OpenNebula how L2 members are described with `NETWORK="YES"` (D7).
- [ ] Parser and planner in `ContextOnly` without system changes; a valid `BRIDGEn` logs that creation is not implemented yet; add `BRIDGE*` to the rerun `unset` list.
- [ ] New suite `test_bridge_plan.sh`.

Acceptance: every conflict is rejected before any write or runtime change (D8 defines the scope of rejection).

### 6. Bridge creation

- [ ] Write members, bridge and assignment atomically and idempotently; apply and verify as in C3.
- [ ] Rollback on `NOT_SAVED`/signals; recovery after `SIGKILL` through `apply.pending`; protect WebGUI edits and user bridges.
- [ ] Include bridge references in the early boot script (open item 1.6).
- [ ] New suite `test_bridge_apply.sh`; document `BRIDGEn`.

Acceptance: bridges survive reboot, an unchanged context changes nothing, runtime membership matches the request.

### 7. Bridge changes and removal

- [ ] Add and remove members of managed bridges; handle a detached member NIC.
- [ ] Agree on an explicit removal and move policy before implementing it.
- [ ] New suite `test_bridge_recovery.sh` with fault injection; update documentation.

### 8. Integration tests (CE 2.9.x, isolated VMs with snapshots)

- [ ] Clean install, DNS change, recovery after interruption, hard reset, event bursts, missing ISO.
- [ ] Early boot (Q8): since 0.4.37 `ContextOnly` queues `devd` event runs while `/var/run/booting` exists (`ContextOnly`, `queue-runner.sh`). Still to do: confirm on CE 2.9.2 that the default gateway is no longer lost during boot, and decide whether the boot service `usr/local/etc/rc.d/pfcontext.sh`, which does not check `/var/run/booting`, needs it.
- [ ] All `PF_CONTEXT` modes and log levels; confirm that a reboot clears `/var/run`, including `pfcontext.policy.verified`.
- [ ] Bridges in OpenNebula, including allowed and blocked transit traffic with VNet anti-spoofing and security groups recorded.

### 9. Release

- [ ] Align `README.md`, `CONTEXT.md`, `INSTALL.md`, `RELEASE_NOTES.md` and `tests/README.md` with the code.
- [ ] Verify install, upgrade, rollback and removal of the package, including preservation of the policy file, `config.xml`, SSH keys and `firstboot`.

## 8. Open decisions

| ID | Question | Proposal |
| --- | --- | --- |
| D1 | No context device and no stored policy | Keep current behaviour (management enabled) |
| D2 | Device present but unreadable, no stored policy | Fail closed and retry; choose a diagnostics channel (`logger` or exit status) |
| D3 | Unknown log level | One `WARN`, use `INFO`, do not block configuration |
| D4 | Does `Disable` cover package maintenance? | No: `newsyslog` sync and deferred devd reload remain |
| D6 | Single-member bridge | Reject |
| D7 | `NETWORK="YES"` values for bridge members | Verify; reject members with L3 settings |
| D8 | Invalid `BRIDGEn` | Decide: block the whole run, or only the network part and keep password/SSH access |
| Q8 | Early boot contextualization | Event runs wait for the end of boot (0.4.37); the rest is in stage 8 |
| Q9 | Bridge API in CE 2.9.x | Compare sources in stage 5 |

D5 is resolved (2026-11-29): an invalid `TYPE` logs a warning and gets a free OPT role.

## 9. Next steps

1. Rebuild the golden image with the current package (`packages/`, 0.5.04) using `pfcontext-golden-image --all`, deploy clones and compare certificates and SSH host keys (0.4.41).
   Check `ResizeZfs` (0.4.42–0.4.44) on a CE 2.9.2 VM with a snapshot and console: still open.
   Then finish MAC matching for clones (reproduced on CE 2.9.2 with 0.4.40): the `ContextOnly` part (matching by `hwaddr`, setting the active address) is in 0.4.45 and waits for a check on a clone; replacing an inherited `spoofmac` early at boot is still open.
2. Make the project CE 2.9.x only: remove the CE 2.8.x target from `build-package.sh`, its tests and `INSTALL.md`.
3. Fix bridge references (1.6) and run the native checks for 1.2–1.4.
4. Start stage 2 with baseline measurements.

## 10. Verification log

| Date | Version / commit | Result |
| --- | --- | --- |
| 2026-11-29 | 0.4.29, `133534a` | Baseline: 454 passed; 28 ShellCheck findings in 16 files |
| 2026-11-29/30 | 0.4.30–0.4.32, `c2750c3` | 459 passed before the final version bump; Context7 unavailable; self-review only |
| 2026-11-30 | 0.4.33–0.4.34, `d031ca0` | 463 passed. CE 2.9.2: upgrades, unchanged runs, interface write, NIC add/removal, freed number, reboot passed; first reboot after renaming stopped at the console prompt |
| 2026-11-30 | 0.4.35, `c58ae82` | 466 passed. CE 2.9.2: renaming at boot passed; removal while powered off stopped at the prompt |
| 2026-11-30 | 0.4.36, `471f4e7` | 468 passed. CE 2.9.2: boot after powered-off removal passed |
| 2026-11-30 | 0.4.36, `9fed3c9` | CE 2.9.2: replacing a NIC (new MAC) within one power-off passed; with an overlapping subnet, LAN access was lost while `pf` was enabled |
| 2026-11-30 | 0.4.37 | 470 passed. CE 2.9.2: event runs deferred during boot; NIC replacement in the LAN subnet kept the LAN route and access |
| 2026-11-30 | 0.4.37, `9068e2a` | New CE 2.9.2 VM: installation from `packages/`, first contextualization (LAN, DNS, hostname, password, SSH key) and first reboot passed; `ResizeZfs` repaired the GPT backup header and grew the pool |
| 2026-12-01 | 0.4.38–0.4.39 | 473 passed. CE 2.9.2 with 0.4.38: DHCP cleanup and unchanged `SSH_ENABLE=YES` passed. DHCPv6 cleanup (0.4.39) and SSH switching not checked on pfSense: the VM was unreachable |
| 2026-12-01 | 0.4.39 | CE 2.9.2: fresh installation removed the default DHCP and DHCPv6 settings; `SSH_ENABLE=YES` enabled SSH. An image redeploy got new SSH host keys (taken before SSH was enabled) but kept the web GUI certificate and key |
| 2026-12-01 | 0.4.40 | 475 passed. CE 2.9.2: upgrade recorded nothing; with a simulated installation record the certificate was held until the boot marker was removed, then replaced |
| 2026-12-01 | 0.4.40 | CE 2.9.2: fresh installation, power-off, start: certificate replaced 23 s after boot, served by the web GUI, old one deleted, no errors; SSH host keys unchanged |
| 2026-12-01 | 0.4.40 | CE 2.9.2: `SSH_ENABLE` `NO` then `YES` switched SSH (log); a hot-added NIC in the LAN subnet became OPT1, the LAN route and access were kept; access through it not confirmed, accepted as done |
| 2026-12-01 | 0.4.40 | CE 2.9.2, clone of an image with new MACs: certificate replaced after boot; SSH host keys came from the image; context not applied to WAN and LAN (inherited `spoofmac`) |
| 2026-12-01 | 0.4.41 | 477 passed (automated only) |
| 2026-12-01 | 0.4.42 | 477 passed (automated only). Phase ordering matched the previous code in 128 comparisons, label resolution in 576 |
| 2026-12-02 | 0.4.43 | 477 passed (automated only) |
| 2026-12-02 | 0.4.44 | 478 passed (automated only); a resumed run with a lagging pool is retried through the queue |
| 2026-12-03 | 0.4.45 | 495 passed (automated only); `WAN_IF`/`LAN_IF` (17 new cases) and matching by the permanent MAC. Reviewed by a second reviewer: plan and code, one blocker and one major finding fixed |
| 2026-12-03 | 0.4.45 | CE 2.9.2 (installed from `packages/`, boot run clean; the web GUI certificate and SSH host keys were replaced once): `WAN_IF='ETH0'`/`LAN_IF='ETH1'` equal to the roles in `config.xml` gave no change and no errors |
| 2026-12-03 | 0.4.45 | CE 2.9.2: `WAN_IF='ETH51'` rejected (`Invalid WAN_IF`, permanent error, event failed); `config.xml`, addresses, route and `pf` unchanged. After the context was corrected the next run was clean and the failure record and `net.pid` were gone |
| 2026-12-03 | 0.4.45 | CE 2.9.2: `LAN_IF='ETH4'` without `ETH4_MAC` rejected (permanent `missing_lan_if_mac`), nothing changed, access kept; clean run after the correction. A NIC hot-added into the LAN subnet became OPT1 with an overlapping-subnet warning and access was kept |
| 2026-12-04 | 0.5.01 | 517 passed (automated only); `pfcontext-golden-image` (21 new cases, the package has 22 files). Reviewed by a second reviewer: the plan, the changed plan (default password reset), the code (four major findings fixed) and the final acceptance; not tested on pfSense |
| 2026-12-04 | 0.5.02 | 527 passed (automated); early network context and the address-free image checked natively on CE 2.9.2 (template and two clones: roles by MAC, addresses from the context before the interfaces start, console without Enter on the first clone); two reviewers approved the code |
| 2026-12-04 | 0.5.03 | strict `WAN_IF`/`LAN_IF`; a wrong one is ignored and the other applied (530 automated). CE 2.9.2, one clone: valid values unchanged; swap of roles by MAC worked; `WAN_IF='eth2'` ignored with a valid `LAN_IF`, roles and addresses kept, exit 0. Role conflicts not checked on pfSense (they need a third NIC) |
| 2026-12-05 | 0.5.04 | `pfcontext-golden-image --all` empties the logs and, with `--clean-backups`, deletes the configuration backups (533 automated); found by inspecting a clone of a 0.5.03 image (CE 2.9.2); two independent reviews, findings fixed. Checked natively the same day (CE 2.9.2, one template, one clone): no template revisions in the backups, logs from the clone start, clone network and certificate from the context, `--verify-clone` passed; only the shutdown records, the manifest and the package dates remain. |
