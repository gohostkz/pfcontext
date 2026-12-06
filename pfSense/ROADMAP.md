# pfcontext roadmap

Status of the work on `pfcontext` for pfSense CE 2.9.x (FreeBSD 16 amd64). Work follows [AGENTS.md](AGENTS.md). Released changes: [CHANGELOG.md](CHANGELOG.md).

Statuses: **done** (released), **in progress**, **open** (known, not done), **planned**.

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
- [ ] **Console assignment prompt:** it can still appear if WAN or LAN lost its NIC, the context is unreadable, a removed NIC's role was renamed, or a VLAN, QinQ, LAGG or PPP entry uses an affected device. Firewall rules and other references to a removed `optN` stay and apply to the NIC that takes the number later. Replacing a WAN or LAN NIC while the VM is off together with a `WAN_IF`/`LAN_IF` change can stop the boot at the prompt (`iface-remap.sh` does not read these variables).
- [ ] **MAC matching on clones (reproduced on CE 2.9.2 with 0.4.40):** `ContextOnly` matched the current `ether` address while pfSense applies the saved `spoofmac` at boot; a clone with new MACs kept the image MACs, the context was not applied and the run ended with exit code 0 without a warning. 0.4.45 matches by `hwaddr` first (automated tests only). Open: replace an inherited `spoofmac` early at boot; warn when nothing matches; check on a clone.
- [ ] **`WAN_IF`/`LAN_IF` native check:** open are explicit values that move one role, Realtek ↔ VirtIO, `ETH50`, the `hwaddr` path with an applied `spoofmac`, a hot-removed adapter.
- [ ] **Route guard in `net-state.sh` (since 0.4.29):** `_pfctx_net_ifconfig_address` treats any change of the default route around `ifconfig` as an error. Reproduced on CE 2.9.2 with 0.5.01 (image WAN `109.248.231.28/24`, context `46.8.79.131/24`): `Default route changed during ifconfig; ownership is unknown`, no gateway step, no `config.xml` write, `RETRY_PENDING`, retried by `queue-runner` after about two minutes; meanwhile no LAN address and no default route. The early step (0.5.02) and an image without addresses avoid it on a cold boot; a live subnet change on a running VM, a late CD-ROM, DHCP-origin routes and images configured before 0.5.02 still hit it. Needed: a native check on a VM with a static WAN that shows who removes the route and the exact `route delete` selector; regression cases for a subnet change with a new LAN in one pass, rollback restoring address and route, and a foreign default route.
- [ ] **Early network context, open items:** the config cache can survive a kill between rename and invalidation (the early step writes no apply intent); the image script prepares physical roles only (an address on a VLAN/bridge role, `system/dnsNgw` and provider alias fields stay); a `config.xml` save between the image preflight and the commit is not re-checked; on a configured VM the early step rewrites the network from the context again after a manual XML change; a password over 72 bytes is rejected later by the boot service; with an empty `defaultgw4` and several inherited gateways the early step does not check the default; no test delivers a signal while the context disc is mounted.
- [ ] **Early network context, native check:** open are a clone without the CD-ROM, a second boot, a DHCP segment, an image configured before 0.5.02. The timing of the early step and whether `cd0` is readable at that point are not measured. The first console menu is correct only if the CD-ROM is readable when the hook runs.
- [ ] **`pfcontext-golden-image`, native check:** open are the comparison of the certificate and SSH host keys of two clones and the fingerprints served by `sshd`; booting the template once and confirming that `--check` and `--all` then refuse it. Not implemented: the `hostid`/Netgate identifier.

### Stage 2: optimization and test maintenance (in progress)

Goal: fewer processes, reads and `xml` calls with equivalent behaviour. Acceptance: `ContextOnly` remains one file, no safety check weakened, tests without weaker assertions, a before/after table.

- [x] Measure the baseline (first run, unchanged run, one changed interface): `sh tests/measure_baseline.sh` (mocked FreeBSD tools, 3 scenarios A/B/C). Baseline on 0.5.06 for A / B / C: external command calls via wrappers (without lock wait/release) 569 / 408 / 498; `xml sel` 59 / 47 / 59; `xml ed` 7 / 0 / 1; live `config.xml` reads 28 / 12 / 18; `config.xml` writes 1 / 0 / 1; reload mock calls 2 / 0 / 1. Compare O1–O3 against these numbers; the count of external calls is not the count of all processes (shell subshells are not counted).
- [ ] **O1:** one helper for `ETHx_*`/`ETHERNETx_*` parsing (gateway, DNS, rerun cleanup).
- [ ] **O2:** batch `xml ed`/`xml sel` calls per interface.
- [ ] **O3:** one list of protected control variables instead of the duplicated save/restore blocks.
- [ ] Remove repeated reads, excess nesting and temporary states.
- [ ] Whether every XML-only interface change needs `restartallwan` (`pfctl.sh` requests it whenever the interfaces section differs; `AGENTS.md` §17.3).
- [ ] Test maintenance: assertions that pass by accident or skip silently.
- [ ] Move the stateful network mocks, the XML fixture builder and the sandbox setup shared by `tests/measure_baseline.sh` and `tests/test_idempotency_reconcile.sh` into one test helper (the review accepted the copies for the baseline task only).
- [ ] `test_config_concurrency.sh` case 17 fails in the reviewer's sandbox (0 of 132 runs on the development host): `/proc/locks` shows no entry for the `flock` that a process really holds (the visibility of locks there is limited, probably by a PID namespace; not confirmed), so the wait loop at lines 500-506 times out. Three rewrites (`/proc/locks`, `wchan` with a fallback, `wchan` without one) were rejected in review and reverted. Open: a reliable wait probe that does not depend on `/proc/locks` (compare PID and device:inode, check the writes of A and B before a SKIP).
- [x] Tests before O1/O3 added in `test_idempotency_reconcile.sh`: t76 (the saved and restored control-variable lists of `ContextOnly` are equal) and t77 (a rerun drops every `ETH<n>_`/`ETHERNET<n>_` value and keeps other variables). Case 24 of `test_config_concurrency.sh` checks only protection against override, not the lists.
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
| 9 | Alignment of the documentation with the code; check of install, upgrade, rollback and removal | 1–8 |

None of stages 3–9 is implemented; their designs are in the git history of this file.
