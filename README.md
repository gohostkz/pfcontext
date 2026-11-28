# pfcontext

> Status: 0.4.29 is a pre-release. Versions 0.4.27–0.4.28 were tested on real pfSense CE 2.9.2; the 0.4.29 change is covered by automated tests only. DNS change and clean installation have not been verified. CE 2.8.x has not been tested on a real system.

## Download

| pfSense | ABI | Package |
| --- | --- | --- |
| CE 2.9.x | `FreeBSD:16:amd64` | [pfcontext-0.4.29-freebsd16.pkg](https://github.com/gohostkz/pfcontext/releases/download/v0.4.29/pfcontext-0.4.29-freebsd16.pkg) |
| CE 2.8.x (not tested on a real system) | `FreeBSD:15:amd64` | [pfcontext-0.4.29-freebsd15.pkg](https://github.com/gohostkz/pfcontext/releases/download/v0.4.29/pfcontext-0.4.29-freebsd15.pkg) |

[Checksums](https://github.com/gohostkz/pfcontext/releases/download/v0.4.29/SHA256SUMS) · [Release page](https://github.com/gohostkz/pfcontext/releases/tag/v0.4.29) · [What changed](RELEASE_NOTES.md) · [Full history](pfSense/CHANGELOG.md)

The release file links start working once the release is published.

```sh
sha256 -q pfcontext-0.4.29-freebsd16.pkg      # compare with SHA256SUMS
pkg add ./pfcontext-0.4.29-freebsd16.pkg      # requires xmlstarlet to be installed
```

## Purpose

OpenNebula VM contextualization package for **pfSense CE 2.8.x (FreeBSD 15 amd64)** and **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`iso9660/CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion without modifying `/etc/rc.initial`.

## Package & Repository Structure

The package is built via `pfSense/build-package.sh` as separate FreeBSD `pkg(8)` packages and local `pkg repo` catalogs for `FreeBSD:15:amd64` (CE 2.8.x) and `FreeBSD:16:amd64` (CE 2.9.x), depending on `textproc/xmlstarlet`.

| Path | Description |
| --- | --- |
| `pfSense/build-package.sh` | Builds verified `.pkg`, `.sha256`, `SHA256SUMS`, and local `pkg repo` for both target ABIs using atomic staging. |
| `pfSense/INSTALL.md` | Deployment, upgrade, reinstall, rollback, removal, legacy migration, and diagnostics guide. |
| `pfSense/usr/local/etc/rc.d/pfcontext.sh` | Native one-shot boot service (runs `ResizeZfs` then `ContextOnly` once per OS boot without blocking `rc.bootup`). |
| `pfSense/etc/context.d/ContextOnly` | Main contextualization orchestrator (ISO mount, MAC-based role mapping, DNS, hostname, password, SSH, atomic XML sync, reload). |
| `pfSense/etc/context.d/VERSION` | Package semantic version (`0.4.29`). |
| `pfSense/etc/context.d/modules/ResizeZfs` | Safe, idempotent GPT root partition and ZFS/UFS filesystem expansion anchored to mounted `/`. |
| `pfSense/etc/context.d/modules/lock.sh` | Shared `flock`/`lockf` serialization (fd 5/6/7/8/9), XML/hash helpers, event queue, PF helpers, structured logging with secret redaction, boot ID, and `pkg.busy` guard. |
| `pfSense/etc/context.d/modules/net-state.sh` | Runtime interface/route/resolver snapshots, targeted rollback, RFC 5952 IPv6 DNS comparison, and post-reload gateway reconciliation. |
| `pfSense/etc/context.d/modules/sync-conf.sh` | Atomic compare-and-swap `config.xml` commit under `/tmp/config.lock` with bounded backup pruning. |
| `pfSense/etc/context.d/modules/pfctl.sh` | WAN `blockpriv`/`blockbogons` XML policy and reload flag calculation. |
| `pfSense/etc/context.d/modules/reload-iface.sh` | Native pfSense `restartallwan`/`rc.reload_all` apply, stale `config.cache` cleanup, DNS apply, and write-ahead PF/watchdog marker transactions. |
| `pfSense/etc/context.d/modules/pfctl_off` | Minute cron guard reconciling `pf(4)` state with `/var/run/pfctlcontext.pid` and `.intent`. |
| `pfSense/etc/context.d/modules/queue-runner.sh` | Minute cron worker processing deferred/retry/orphaned `resize.*` and `ContextOnly` queues (and reaper-safe deferred `devd` reloads). |
| `pfSense/etc/context.d/modules/addsshkey.sh` | Synchronizes `SSH_PUBLIC_KEY` to `config.xml` and `/root/.ssh/authorized_keys` safely. |
| `pfSense/etc/phpshellsessions/ChangePassTool` | Native pfSense PHP playback script updating `admin` password via `stdin` and `write_config()`. |
| `pfSense/etc/devd/context.conf` | `devd(8)` rules for `iso9660/CONTEXT`, `GEOM DEV SIZECHANGE`, `ETHERNET IFATTACH`, and physical NIC `IFNET DETACH`. |
| `pfSense/etc/cron.d/context` | System cron entries (`pfctl_off` and `queue-runner.sh`); no legacy `@reboot` delay. |
| `pfSense/usr/local/etc/newsyslog.conf.d/pfcontext.conf` | Native `newsyslog(8)` log rotation rule (`640`, `7 x 1024 KiB`, `JBCN`) synced to `/var/etc/newsyslog.conf.d/pfcontext.conf`. |
| `pfSense/pkg/pkg-*` | Standalone `pkg(8)` lifecycle hooks with `pkg.busy` coordination, PID-reuse protection, `pkg(8)` reaper safety, and safe `/etc/cron.d/context.pkgsave` migration. |

## Supported Context Variables (`context.sh`)

| Variable | Values | Behaviour |
| --- | --- | --- |
| `SET_HOSTNAME` | hostname | Sets the system hostname. |
| `ETHx_MAC`, `ETHx_TYPE` | MAC; `wan`/`lan`/`optN` | Maps a physical NIC to a pfSense role. `ETHERNETx_*` is the fallback prefix. |
| `ETHx_IP`, `ETHx_MASK`, `ETHx_GATEWAY` | IPv4 | Static addressing. |
| `ETHx_DNS` | space-separated addresses | DNS resolvers (at most 4). |
| `WAN_GATEWAY` | IPv4 | Used only when the WAN interface has no `ETHx_GATEWAY`. |
| `PASSWORD`, `PASSWORD_ROOT` | up to 72 bytes | `admin` password; `PASSWORD_ROOT` overrides `PASSWORD`. |
| `SSH_PUBLIC_KEY` | one OpenSSH key per line | Keys are only **added** to `config.xml` and `authorized_keys`; nothing is removed. A key deleted in the WebGUI returns while it stays here. One invalid or conflicting line refuses the whole update. |
| `PFCTL` | `YES`/`1`, `NO`/`0` (case-insensitive) | `NO` **disables** `pf` and keeps it disabled; `YES` enables it. **Unset or empty: `pf` is not touched** (since 0.4.29; earlier versions disabled it). Other values change nothing. An earlier `NO` stays in effect until `YES`. |
| `BLOCK_PRIVATE_NETWORKS`, `BLOCK_BOGON_NETWORKS` | `YES` (default) / `NO` | `YES` blocks private / bogon networks on WAN. |
| `RC_RELOAD_IFACE`, `RC_RELOAD_ALL` | `YES` / `NO` (default) | Force an interface restart / a full service reload. |
| `FIRST_BOOT` | `YES` / `NO` (default) | Force the first-boot block. |

Disk: automatic root GPT ZFS/UFS expansion via `ResizeZfs` (no variables required).

## Build, Install & Test

See [pfSense/INSTALL.md](pfSense/INSTALL.md) for full build, installation, upgrade, rollback, and legacy migration instructions.

```sh
# Build packages and local repos for both CE 2.8.x and CE 2.9.x
cd pfSense && ./build-package.sh

# Run full isolated regression suite
cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh
```
