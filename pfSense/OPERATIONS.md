# pfcontext — build, package and diagnostics

Maintainer and operator reference. Installation and golden image: [INSTALL.md](INSTALL.md). Context variables: [CONTEXT.md](CONTEXT.md).

## 1. Build

Targets: CE 2.9.x `FreeBSD:16:amd64`, directory `dist/pfsense-2.9-freebsd16/`. CE 2.8.x is not supported; `build-package.sh` can still produce `dist/pfsense-2.8-freebsd15/` (`--target all` is its default), but that package is not published or tested on pfSense.

Requires a real FreeBSD `pkg(8)` binary (`pkg` / `pkg-static` with `create` and `repo`); simulated builds are rejected.

```sh
./build-package.sh --target ce29
```

| Option / variable | Default | Description |
| --- | --- | --- |
| `--target <all\|ce28\|ce29\|custom>` | `all` | Target ABI(s). |
| `--src-dir <DIR>` | script dir | Source directory (`etc/`, `usr/`, `pkg/`). |
| `--out-dir <DIR>` | `./dist` | Output directory. |
| `--no-repo` | off | Only `.pkg` and `.sha256`, without `repo/`. |
| `PFCTX_PKG_BIN=/path/to/pkg` | auto | Explicit `pkg` binary. |
| `PFCTX_REPO_KEEP_OLD=1` | `0` | Keep older `.pkg` archives in `repo/` for rollback. |

After building a new version, replace the files in `packages/` with `pfcontext-<VERSION>-freebsd16.pkg` and regenerate `packages/SHA256SUMS`.

### 1.1 Package Contents (22 files, `root:wheel`)

| Mode | Files |
| --- | --- |
| `0755` (11) | `/usr/local/etc/rc.d/pfcontext.sh`, `/etc/context.d/ContextOnly`, `/etc/context.d/modules/ResizeZfs`, `/etc/context.d/modules/iface-remap.sh`, `/etc/context.d/modules/pfctl_off`, `/etc/context.d/modules/queue-runner.sh`, `/etc/phpshellsessions/ChangePassTool`, `/etc/phpshellsessions/pfctxDhcpCleanup`, `/etc/phpshellsessions/pfctxGuiCert`, `/etc/phpshellsessions/pfctxSshd`, `/usr/local/sbin/pfcontext-golden-image` |
| `0644` (11) | `/etc/context.d/VERSION`, `/etc/context.d/modules/{lock,net-state,pfctl,sync-conf,reload-iface,addsshkey,sshd}.sh`, `/etc/cron.d/context`, `/etc/devd/context.conf`, `/usr/local/etc/newsyslog.conf.d/pfcontext.conf` |

Verify before publishing:

```sh
VERSION=0.5.04   # the version being published
(cd dist/pfsense-2.9-freebsd16 && sha256sum -c pfcontext-${VERSION}.pkg.sha256)
pkg info -F dist/pfsense-2.9-freebsd16/pfcontext-${VERSION}.pkg
pkg info -l -F dist/pfsense-2.9-freebsd16/pfcontext-${VERSION}.pkg
```

## 2. Diagnostics

### 2.1 Recovery states

| Condition | Behaviour | Operator action |
| --- | --- | --- |
| GPT `[MODIFIED]` (`ResizeZfs`) | No `gpart commit` or `gpart undo`; expansion stops. | Inspect the pending `gpart` transaction manually. |
| `resize.failed.*` | Kept for diagnosis (the 5 newest); does not block later runs. | Read the reason in the record and `context.log`; check the disk and pool. |
| Early boot: ambiguous interface match | `config.xml` unchanged, boot continues (`RES:SKIPPED`); pfSense may ask for interface assignment. | Assign interfaces on the console by MAC address; compare with `/cf/conf/backup/`. |
| Early boot: context disk unusable | Assignments of missing NICs are kept; device names are corrected where possible. | Check that the context CD-ROM is attached. |
| Default route changed without a confirmed owner | The route is not restored automatically; the network snapshot stays under `/tmp/pfctx_net.*` (its path is logged only on signal or rollback errors). | Check the routing table and interface config manually. |

### 2.2 Log format (`/var/log/context.log`)

All modules log via `pfctx_log` (`modules/lock.sh`) with secret redaction (passwords, hashes, SSH keys):

```text
YYYY-MM-DD HH:MM:SS [LEVEL] [pfcontext:VERSION] [PID:...] [RUN:RUN_ID] [SRC:EVENT_SOURCE] [MODULE] [RES:RESULT] [RC:CODE] message
```

| Field | Values |
| --- | --- |
| `LEVEL` | `INFO`, `WARN`, `ERROR`, `DEBUG` (`PFCTX_LOG_DEBUG=1`) |
| `SRC` | `early-boot`, `boot`, `cdrom`, `ifattach`, `ifdetach`, `devd_geom`, `cron`, `queue_runner`, `rc.d`, `net_change`, `deferred`, `manual`, `golden-image` |
| `RES` | `OK`, `CHANGED`, `UNCHANGED`, `SKIPPED`, `ERROR`, `PARTIAL`, `RECOVERED`, `DEFERRED` |

### 2.3 Rotation (`newsyslog`)

`/usr/local/etc/newsyslog.conf.d/pfcontext.conf` is synced to `/var/etc/newsyslog.conf.d/pfcontext.conf` by `pkg-post-install` and `rc.d/pfcontext.sh` (works with `/var` on a RAM disk):

```text
/var/log/context.log   root:wheel     640   7      1024  *     JBCN
```

`640` (`root:wheel`), 7 archives, rotation at `1024 KiB`, `J` (`bzip2`), `B` (no rollover banner), `C` (create), `N` (no `syslogd` signal).

### 2.4 Commands

```sh
pkg info -l pfcontext
/usr/local/etc/rc.d/pfcontext.sh status
tail -n 100 /var/log/context.log
grep iface-remap /var/log/context.log
cat /etc/rc.custom_boot_early
newsyslog -n -v -f /var/etc/newsyslog.conf.d/pfcontext.conf
newsyslog -n -v /var/log/context.log
ls -la /var/run/pfcontext.* /var/run/pfcontext.events/ /etc/context.d/firstboot
PFCTX_LOG_DEBUG=1 /etc/context.d/ContextOnly
```
