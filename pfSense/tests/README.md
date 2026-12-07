# pfcontext isolated regression test suite

The `tests/` directory contains standalone regression tests that exercise the `pfcontext` scripts without touching a live pfSense configuration (`/cf/conf/config.xml`), system users, network interfaces or the `pf` packet filter.

The build script targets CE 2.9.x. The default `--target all` also writes a top-level `SHA256SUMS`.

## Layout

- `tests/run.sh` — runner for all `tests/test_*.sh` suites.
- `tests/test_password.sh` — password handling, `ChangePassTool`, `bcrypt` limits (72 bytes), `stdin` read timeouts, partial failure handling and consistency of `sync-conf.sh` / `reload-iface.sh`.
- `tests/test_pfctl.sh` — module `etc/context.d/modules/pfctl.sh` (WAN detection without relying on `$network`, idempotent `blockpriv`/`blockbogons`, XML tag deduplication, `RC_RELOAD_IFACE` control, XML error handling and blocking of unsafe synchronization).
- `tests/test_gateway.sh` — `WAN_GATEWAY`, `defaultgw4`, `route`, IPv4 validation, route rollback on failure and distinct handling of `diff` exit codes (`0`/`1`/`>=2`) in `sync-conf.sh`.
- `tests/test_dns.sh` — DNS processing (`ETHx_DNS`/`ETHERNETx_DNS`, WAN priority and interface order, 1–4+ servers, IPv4/IPv6 validation and deduplication), consistency of `config.xml`/`resolv.conf` with pfSense (`Unbound` resolver/forwarding, `dnsmasq`, `no_system_dns`, `dnslocalhost`, dynamic DHCP `nameserver_*`/`searchdomain_*`), preservation of unrelated XML settings, no redundant rewrites or restarts, rollback on XML save failure, recovery after drift, the write-ahead life cycle of `PFCTX_DNS_PENDING_FILE` (write/delete failures, `SIGKILL`, `SAVED`/`UNCHANGED`/`NOT_SAVED`, `RC_RELOAD_ALL`), strict PHP dependency checks, pfSense API / `is_service_running()` return codes and post-verification of the real `resolv.conf` (33 scenarios).
- `tests/test_config_sync.sh` — atomic `config.xml` saving, XML validation with `xmlstarlet`, preservation of permissions and symlinks, protection against concurrent changes, preservation of `bcrypt-hash` and SSH keys, error and signal handling (27 scenarios).
- `tests/test_config_concurrency.sh` — consistency of the source XML copy, tracking of expected `ChangePassTool` changes, integration with the pfSense `/tmp/config.lock` (interaction with PHP `flock()`, timeout, release on `SIGTERM`/`SIGKILL`), commit states (`NOT_SAVED`/`SAVED_UNVERIFIED`), `addsshkey.sh` audit and protection of internal variables from being overridden in `context.sh`, provable lock ownership (FreeBSD `lockf(1)` model, `tests/fixtures/lockf_freebsd_model.py`), the `authorized_keys` race with the WebGUI `local_user_set()`, multiple keys in `SSH_PUBLIC_KEY` (ND-02) (34 scenarios).
- `tests/test_context_concurrency.sh` — serialization of `ContextOnly` runs (`/var/run/pfcontext.lock`), deferred events (`EX_TEMPFAIL=75`), abnormal termination (`SIGTERM`/`SIGKILL` without FD leaks), no deadlocks with `ChangePassTool` and `/tmp/config.lock`, strict `XML_BASELINE_FILE` checks, `authorizedkeys` conflicts and isolation of test temporary directories (24 scenarios).
- `tests/test_runtime_recovery.sh` — snapshot of the initial network state, pre-validation, targeted two-phase rollback on `XML_COMMIT_STATE=NOT_SAVED`, protection against overwriting external changes/DHCP/VIP/aliases/independent routes/LAN/PF/passwords, the `SAVED`/`SAVED_UNVERIFIED`/`UNKNOWN`/`UNCHANGED` policies, static WAN gateway reconciliation after `restartallwan`, NIC removal diagnostics and event queue edge cases (`PFCTX_MAX_RERUNS`, `inflight.*`, cleanup of own `ev.*`) (62 scenarios; the default route is rolled back only when both the gateway and the interface match `ROUTE_ID`).
- `tests/test_event_queue.sh` — event queue life cycle (`PENDING` -> `INFLIGHT` -> `ACKNOWLEDGED` / `RETRY_PENDING` -> `PERMANENT_FAILED`), the once-a-minute handler `modules/queue-runner.sh`, resilience to PID reuse for orphaned `inflight.*`, unavailable CD-ROM and missing `context.sh`, `/tmp/config.lock` timeout, backoff retries and protection against loops on permanent errors, no self-generated events, `SIGKILL` after network changes (keeping WebGUI edits) and idempotency without redundant restarts (22 scenarios).
- `tests/test_idempotency_reconcile.sh` — strict `ContextOnly` idempotency, no redundant restarts or XML rewrites, `ETHx`/`ETHERNETx` deduplication, MAC-based interface matching for different network drivers, detection of runtime↔XML drift without `net.pid`, recovery after `SIGKILL` and preservation of unrelated/DHCP/VIP settings, `TYPE` handling, virtual and duplicated roles, MAC-bound OPT roles, the early boot script `iface-remap.sh`, boot deferral, `SSH_ENABLE`, the one-time DHCP cleanup and the replacement of the web GUI certificate and SSH host keys, `WAN_IF`/`LAN_IF` (values, errors without changes, `TYPE` conflicts, driver and order changes, `hwaddr`, gateway, DNS, no `eval`), the strict `ETH0`–`ETH50` format with an ignored wrong variable and a valid one applied, refused role conflicts (`duplicate_wan_lan_if`, `ignored_<role>_if_conflict`, `role_nic_conflict`), and the early network context `ContextOnly --early` (writes only `config.xml`, skips without a CD-ROM or on a foreign mount, refuses a removed role, a missing NIC and an off-link gateway) (79 scenarios; t79 emulates xmlstarlet with libxml2 2.15 (pfSense CE 2.9.2), which prints `&#xFFFD;` for a control character in `xml sel` output; the `SSH_ENABLE` and certificate/SSH key replacement cases t44, t46 and t47 use pfSense stubs and do not check real sessions, anti-lockout or WAN access).
- `tests/test_pfctl_runtime.sh` — runtime `pf(4)` control in `reload-iface.sh` and `pfctl_off`: strict parsing of `pfctl -s info`, return code and post-state verification, no false success messages, symlink protection for `pfctlcontext.pid`, serialization of `cron` races through `PFCTX_RUN_LOCK` and `PFCTL` semantics (`YES`/`NO`/unset) (22 scenarios).
- `tests/test_boot_service.sh` — the native boot service `/usr/local/etc/rc.d/pfcontext.sh`, a single run per OS boot, atomic serialization of concurrent calls, the order `ResizeZfs -> ContextOnly`, failures during boot, OS reboot, the life cycle of the first-boot marker without `cron @reboot`/180s, `SIGTERM`/`SIGINT` handling in `queue-runner.sh` and the `INSTALL.md` contract (19 scenarios).
- `tests/test_packaging.sh` — FreeBSD `pkg(8)` builds (`build-package.sh`), CE 2.9.x (`FreeBSD:16:amd64`, `OSVERSION=1600018`) target, atomic staging/repo, `+MANIFEST`, permissions/owners, `pkg repo`, refusal without `pkg` or `xmlstarlet`, clean install, migration (`rc.initial`, `/etc/cron.d/context.pkgsave`), reinstall, upgrade, rollback, removal, protection against PID reuse and the `pkg(8)` process reaper (`devd`/`cron` + `queue-runner.sh`), protection against `pkg` ↔ `ContextOnly`/`ResizeZfs`/`queue-runner.sh`/`pfctl_off`/`boot.lock.worker` races, preservation of lock files/logs/backups, safe removal with `PFCTL=NO`, symlinks, `AGENTS.md` requirements, the early boot hook and the installation records for the DHCP cleanup, certificate and SSH host keys (30 scenarios).
- `tests/test_logging_rotation.sh` — the unified `pfctx_log` log format, `DEBUG` level (`PFCTX_LOG_DEBUG`), propagation of `RUN_ID`/`PFCTX_EVENT_TYPE` to all modules, filtering/masking of confidential data (`bcrypt-hash`, private and OpenSSH keys, `PASSWORD*`), removal of false success messages (`ResizeZfs`, `gpart`/`growfs`, `umount`, `net.pid`), native rotation `/usr/local/etc/newsyslog.conf.d/pfcontext.conf` (`JBCN`) synchronized to `/var/etc/newsyslog.conf.d/pfcontext.conf` on pfSense (including a `/var` RAM disk), preservation of logs/backups and up-to-date `INSTALL.md` (17 scenarios).
- `tests/test_resize_zfs.sh` — `ResizeZfs` audit for FreeBSD 15/16 (ZFS and UFS): detection of the root disk/partition/pool from the actual `/` (`mount -p`, `glabel status -s`, `zpool status -P -L`, `gpart show`), GPT geometry for `4Kn`/`>2 TiB`, fail-closed `diskinfo` and foreign GPT `[MODIFIED]`, refusal on ambiguous or unsafe topologies (mirror/stripe/DEGRADED/GELI/generic `label/*`/MBR/partition type mismatch/blocking swap), repeat safety (no GPT or UFS commands on a full disk; for ZFS only `zpool online -e`), size checks before and after (`gpart show`, `zpool list -H -p`, `df -k /`, `growfs -N /` and `growfs -y /`), recovery after partial expansion, signals and `SIGKILL` (one write-ahead `resize.inflight.*` marker, `PFCTX_RESIZE_LOCK` held while a mutator is alive), queueing of concurrent `GEOM SIZECHANGE` events, automatic completion of `DEFERRED`/`rc=75` through `queue-runner.sh`, the order `ResizeZfs -> ContextOnly`, linear backoff (the delay grows with the attempt number up to a cap) and the `etc/devd/context.conf` contract (40 scenarios; a resumed run with a lagging pool is retried through the queue; `growfs` replies as the CE 2.9.2 base prints them).
- `tests/test_golden_image.sh` — `usr/local/sbin/pfcontext-golden-image` on mocks only: help and argument errors, the read-only `--check` and `--verify-clone`, refusal of a rebooted template, replaced certificate or SSH keys, secret-like elements and extra accounts (paths only), the full `--all` (random admin password, one atomic `config.xml` edit, one-time state, manifest `0600`, power-off after the locks are released), `--keep-admin-password`, confirmation rules, idempotency, failure of `ChangePassTool` or of the commit, busy locks and `pkg`, symlinks, `SIGTERM`, and the removal of addresses, gateways, routes and DNS servers of physical roles (the image keeps `<if>`), refusals for PPP interfaces (also by name such as `pppoe0`), DHCPv6/RA and empty containers, and (0.5.04) emptying the logs and deleting rotated copies, and `--clean-backups` (27 scenarios; the branch of a failing truncation runs only for a user other than root).
- `tests/test_policy_disable.sh` — the execution policy `PF_CONTEXT` (stage 3): `NO` (any case, blanks around it, any way the shell assigns it: `context.sh` is run in an empty environment) leaves `config.xml`, network, password, SSH and `pf` as they are in `ContextOnly`, `ContextOnly --early`, `iface-remap.sh` and `pfctl_off`, keeps `apply.pending`, `dns.pending`, `net.pid` and `pfctlcontext.pid`, writes no first-boot marker and no retry, and does not let `queue-runner.sh` wake `ContextOnly` up for a leftover apply intent; an invalid value (also `Enable` or `Disable`) fails once (`PERMANENT`, `invalid_pf_context`) without later log lines; `YES`, empty or no value applies the context, also right after `NO` without a reboot; an unreadable CD-ROM changes nothing and is retried, while an empty drive (no `iso9660/CONTEXT` label, nothing readable) counts as no context disk; `context.sh` cannot override the decision and a rerun drops `PF_CONTEXT`; disk growth, DHCP cleanup, web GUI certificate and SSH host keys still run; a run that does not reach the end of `context.sh` (syntax error, `exit`, `return`) or a shell that does not start is never enabled, and the isolated run passes no text in arguments, no output to the log, no stdin and no environment an exit status other than 0 after the answer or the time limit is never enabled either; the run gets no service descriptors (run lock), `ContextOnly` checks the value again after sourcing, and `context.sh` runs once per policy read and at most once per queue tick (19 scenarios; a tar archive stands in for the context ISO).
- `tests/test_runner_contract.sh` — isolated tests of the `tests/run.sh` contract: the `FAIL_ON_SKIP=1` policy and the mandatory PHP syntax check (`php -l`) of `ChangePassTool` (6 scenarios).
- `tests/fixtures/config.xml` — XML fixture template for temporary test files.
- `tests/lib_common.sh` — shared helpers for the suites (`report_case`, `run_case`, `skip_case`, binary lookup).
- `tests/lib_netmock.sh` — one copy of the stateful network mocks (`ifconfig`, `route`, `netstat`, `hostname`, `uname`, `mount`, `pfctl`), the `config.xml` fixture builder and the sandbox source patching; used by `test_idempotency_reconcile.sh`, `test_policy_disable.sh` and `measure_baseline.sh`. It is not a suite: `run.sh` only runs `test_*.sh`.
- `tests/lib_xmlmock.sh` — `xmlmock_trunc_out` for `xml` mocks that replace one `xml sel` call with a fixed output: the fixture writes `{FS}`/`{RS}` for the per-load random delimiters of `net-state.sh`, and the helper takes them from the `-o` arguments of the call. Not a suite.

## Requirements

- POSIX-compatible `/bin/sh`
- `php` CLI (a version with `password_hash`, `password_verify`, `stream_select`)
- `python3` (used for isolated emulation of `xml`/`xmlstarlet` on temporary files when `xml` is missing, and for predictable fault-injection checks)
- Standard utilities: `mktemp`, `grep`, `sed`, `diff`, `cp`, `rm`

## Running

Run all tests:

```sh
FAIL_ON_SKIP=1 sh tests/run.sh
```

If the PHP binary is outside the standard `PATH`, set `PHP_BINARY`:

```sh
PHP_BINARY=/path/to/php sh tests/run.sh
```

To run with the real `xmlstarlet` binary (for example on FreeBSD/pfSense) set `XMLSTARLET_BINARY` and `REQUIRE_REAL_XMLSTARLET=1` (if the binary is not found, emulation is off and the suites report `SKIP` or, where the binary is required, `FAIL`):

```sh
REQUIRE_REAL_XMLSTARLET=1 XMLSTARLET_BINARY=/usr/local/bin/xml sh tests/run.sh
```

`run.sh` runs the suites in parallel, one per CPU, each with its own isolated `PFCTX_*` directory; the report keeps a fixed order. `PFCTX_TEST_JOBS=1` runs them one by one. `test_golden_image.sh`, `test_idempotency_reconcile.sh`, `test_policy_disable.sh` and `test_resize_zfs.sh` also run up to 4 cases at once (`PFCTX_CASE_JOBS`, `1` = one by one); this is only for suites whose cases use separate sandboxes (`run_case` / `run_cases_wait` in `lib_common.sh`).

Run a single suite:

```sh
PHP_BINARY=/path/to/php sh tests/test_password.sh
```

## Output format and exit codes

- Every scenario prints a status: `PASS`, `FAIL` or `SKIP`.
- `tests/run.sh` runs a mandatory `php -l` on `ChangePassTool` and every `pfctx*` playback fragment with `<?php` prepended; a missing PHP or a syntax error aborts the run. With `FAIL_ON_SKIP=1` any `SKIP` also produces a non-zero exit code.
- All temporary files are created with `mktemp` and removed when the corresponding suite finishes.
- The tests use pfSense stubs (`pfSsh.php`, `config.inc`, `auth.inc`, `functions.inc`) and do not replace integration testing on a real pfSense/FreeBSD system.

Test case titles and diagnostic messages inside the scripts are in Russian.
