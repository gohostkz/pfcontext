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

## 3. Package behaviour on install, upgrade and delete

| Area | Behaviour |
| --- | --- |
| `/etc/rc.initial` | Never modified or packaged. Boot runs once via `/usr/local/etc/rc.d/pfcontext.sh` (non-blocking, no daemon). |
| Preserved on install, upgrade and delete | `/cf/conf/config.xml`, `/cf/conf/backup/*`, `/var/log/context.log*`, `/root/.ssh/authorized_keys`, `/etc/context.d/firstboot`. |
| Concurrency | `pkg-pre-install` and `pkg-pre-deinstall` set `/var/run/pfcontext.pkg.busy` and wait for the pfcontext locks. |
| `devd` | After `install`/`upgrade` the `devd` reload is scheduled (`/var/run/pfcontext.devd.reload`). After `pkg delete` restart it manually: `pkill -TERM -x devd; /sbin/devd -q -f /etc/pfSense-devd.conf`. |
| Early boot hook | `install`/`upgrade` adds two marked lines to `/etc/rc.custom_boot_early`: `iface-remap.sh` (corrects device names, removes unused default `optN` assignments of NICs removed while the VM was off) and `ContextOnly --early` (writes the network, the host name and the WAN blocks from the context into `config.xml` only; see [CONTEXT.md](CONTEXT.md)). Other content is kept; `pkg delete` removes only these two lines. A disabled, non-`/bin/sh` or symlinked file is left unchanged with a warning. |
| One-time DHCP cleanup | A fresh installation (not an upgrade) schedules the one-time removal of the LAN DHCP and DHCPv6 installer defaults (see [CONTEXT.md](CONTEXT.md#62-lan-dhcp)); `queue-runner.sh` does it via cron within a minute, no reboot needed. Skipped if `/etc/context.d/dhcp.cleanup.done` exists, also after a reinstall. |
| Web GUI certificate | A fresh installation remembers the certificate. After the next boot the recorded `GUI default` certificate is replaced and a web GUI restart is requested; the old certificate is deleted only if nothing uses it. |
| SSH host keys | Remembered by a fresh installation and replaced once after the next boot: keys unchanged since the installation, and keys of a type that did not exist then but was created before that boot; a key changed after the installation is kept (all new keys are generated before an old one is overwritten; a reload of `sshd` is requested, the service is not enabled). Marker `/etc/context.d/sshkeys.installed`. |
| Delete with `PFCTL=NO` | Removes `/var/run/pfctlcontext.pid` without calling `pfctl -e`, keeping admin access. Check the rules before re-enabling `pf` or rebooting. |

## 4. Keep the certificate and SSH host keys on one VM (one-time)

A fresh installation replaces them after the next boot. To keep them on a particular VM, delete the installation records **before that boot** (delete one record to keep only that item):

```sh
pkg install -y xmlstarlet
VERSION=0.5.04   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
rm /etc/context.d/webgui.cert.installed /etc/context.d/sshkeys.installed
ls /etc/context.d/*.installed   # expected: No such file or directory
```

To confirm, run before and after the reboot; the fingerprints must match and `/var/log/context.log` must get no new `Web GUI certificate` or `SSH host keys` line:

```sh
openssl x509 -in /var/etc/cert.crt -noout -fingerprint -sha256
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

- Until the reboot `/var/run/pfcontext.cert.hold` blocks the replacement; leave it in place.
- The effect lasts until pfcontext is removed and installed again. Skipping the replacement this way has not been tested on pfSense.
- **Do not do this on a template VM:** all clones would share the same private keys.
- A certificate whose description does not start with `GUI default` is kept without these steps.
- A replaced certificate can be returned from **Diagnostics > Backup & Restore > Config History** (this restores the whole configuration of that revision; not verified). Replaced SSH host keys cannot be returned.
