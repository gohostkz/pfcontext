# pfcontext — installation and golden image

Native FreeBSD `pkg(8)` package for OpenNebula contextualization on pfSense. Context variables: [CONTEXT.md](CONTEXT.md).

## 1. Target

| pfSense | ABI | Build directory |
| --- | --- | --- |
| CE 2.9.x | `FreeBSD:16:amd64` | `dist/pfsense-2.9-freebsd16/` |

CE 2.8.x is not supported. `build-package.sh` can still produce `dist/pfsense-2.8-freebsd15/` (`--target all` is its default), but that package is not published or tested on pfSense.

## 2. Install, upgrade, remove, rollback

Ready packages are in [`packages/`](../packages/) and in the GitHub release assets. `xmlstarlet` must be installed. Take a VM snapshot before an upgrade.

```sh
pkg install -y xmlstarlet
VERSION=0.5.04   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

| Action | Command on pfSense (`root`) |
| --- | --- |
| Install (local repo) | `pkg update -f -r pfcontext-local && pkg install -y pfcontext` |
| Install (direct `.pkg`) | `pkg add /root/pfcontext-repo/pfcontext-<VERSION>.pkg` (replace `<VERSION>` by the version) |
| Upgrade (local repo) | `pkg update -f -r pfcontext-local && pkg upgrade -y pfcontext` |
| Reinstall (restore the 22 files) | local repo: `pkg install -f -y pfcontext`; direct `.pkg`: `pkg add -f <path-or-url>` |
| Remove | `pkg delete -y pfcontext` |
| Rollback (archive, same ABI) | `pkg add -f /path/to/pfcontext-<OLD_VERSION>.pkg` |
| Rollback (local repo) | `pkg update -f -r pfcontext-local && pkg install -f -y -r pfcontext-local pfcontext-<OLD_VERSION>`; works only if that version is in the repo index (build with `PFCTX_REPO_KEEP_OLD=1`), otherwise use the archive |

After an install, upgrade or rollback: `pkg info pfcontext && cat /etc/context.d/VERSION`.

### Local repository

Enable SSH on pfSense (`System -> Advanced -> Enable Secure Shell`).

```sh
TARGET_DIR="dist/pfsense-2.9-freebsd16"
VERSION=0.5.04   # the version to install

# 1. Copy the new repo next to the current one and verify the checksum
ssh root@host "rm -rf /root/pfcontext-repo.new && mkdir -p /root/pfcontext-repo.new"
scp -r "${TARGET_DIR}/repo/." root@host:/root/pfcontext-repo.new/
scp "${TARGET_DIR}/pfcontext-${VERSION}.pkg.sha256" root@host:/root/pfcontext-repo.new/
# FreeBSD without sha256sum:
# sha256 -c "$(awk '{print $1}' pfcontext-${VERSION}.pkg.sha256)" pfcontext-${VERSION}.pkg
# Switch only if the check passed; the previous repo is kept under a unique name
ssh root@host "cd /root/pfcontext-repo.new && sha256sum -c pfcontext-${VERSION}.pkg.sha256" \
  && ssh root@host 'if [ -d /root/pfcontext-repo ]; then mv /root/pfcontext-repo "/root/pfcontext-repo.old.$(date +%Y%m%d%H%M%S)" || exit 1; fi; mv /root/pfcontext-repo.new /root/pfcontext-repo'

# 2. Register the repo (do not edit the stock pfSense.conf)
ssh root@host 'mkdir -p /usr/local/etc/pkg/repos && cat > /usr/local/etc/pkg/repos/pfcontext-local.conf << "EOF"
pfcontext-local: {
  url: "file:///root/pfcontext-repo",
  enabled: yes,
  mirror_type: "none"
}
EOF'

# 3. Install or upgrade
ssh root@host "pkg update -f -r pfcontext-local && pkg install -y pfcontext"
```

Disable the local repo: `rm -f /usr/local/etc/pkg/repos/pfcontext-local.conf`.

### What the package does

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

## 3. Golden image (VM template)

Two steps on the template VM, as `root`. Do **not** reboot the template between them or afterwards: the first boot replaces the web GUI certificate and the SSH host keys, and all clones would share the new ones. If it was booted, repeat both steps.

**1. Install the package.** Reinstall if the template was rebooted after an earlier installation (an upgrade records neither the certificate nor the SSH host keys):

```sh
pkg delete -y pfcontext     # skip if not installed
pkg install -y xmlstarlet
VERSION=0.5.04   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

**2. Prepare the image** (no arguments prints the help):

```sh
pfcontext-golden-image --check    # read-only readiness report
pfcontext-golden-image --all      # full preparation, then power off
```

Take the image after the power-off.

| Option (only with `--all`) | Effect |
| --- | --- |
| `--keep-admin-password` | Do not change the admin password. Clones without `PASSWORD` or `PASSWORD_ROOT` in the context keep the template password. |
| `--clean-backups` | Also delete `/cf/conf/backup/config-*.xml`, `backup.cache` and the `config.xml.*` copies. Without it the backups stay in the image. |
| `--no-poweroff` | Do not power off; run `shutdown -p now` yourself, without a reboot. |
| `--dry-run` | Show the plan and the warnings, change nothing. |
| `--yes` | Do not ask for confirmation (needed without a terminal). |

### What `--all` does, in this order

1. Checks, summary and confirmation (type `RESET`, or `YES` with `--keep-admin-password`), then the run and resize locks.
2. Replaces the `admin` password with an unstored random one (unless `--keep-admin-password`).
3. One atomic `config.xml` commit: clears the `admin` SSH keys, anonymizes `revision/username` and `revision/description`, resets a disabled SNMP community to `public`, and removes what a clone gets from the context: on physical WAN/LAN/OPT roles the IPv4/IPv6 addresses, gateways (also `dhcp`/`dhcp6`) and `spoofmac`, all `gateways/gateway_item`, `defaultgw4/6`, `staticroutes/route` and `system/dnsserver`. The roles keep `if`, `descr` and `enable` (pfSense treats them as "None").
4. Removes `/root/.ssh/authorized_keys`, the pfcontext one-time state (`firstboot`, `net.pid`, the apply and DNS pending markers, the event queue), the root shell history and the pkg cache.
5. Writes `/etc/context.d/golden-image.manifest` (`0600`: version, date, SHA-256 of the certificate and SSH public keys, `admin_password_reset`).
6. Deletes the configuration backups (with `--clean-backups`), then empties the logs.
7. Releases the locks and runs `shutdown -p now`.

### Refusals and warnings

- **Refused before any change:** a rebooted template (`/var/run/pfcontext.cert.hold` missing), missing or mismatched installation records of the certificate or SSH host keys (also an invalid admin `bcrypt-hash` with `--keep-admin-password`), a non-`GUI default` certificate, a user other than `admin`, a CA, CRL or extra certificate, enabled SNMP, secret-like elements (VPN keys, pre-shared keys, bind passwords, tokens; only their XML paths are listed, nothing is removed), PPP interfaces, `gateway_group`, a firewall rule with a gateway, virtual IPs, an enabled DHCP server, an enabled DHCPv6 server or Router Advertisements. If the template was rebooted, reinstall the package. Turn DHCP, DHCPv6 and Router Advertisements off on the template before `--all` if they are still enabled (keep console access); never reboot the template.
- **Warned only:** NAT rules, aliases, static maps, host overrides and VLAN/bridge/LAGG entries that can hold addresses; configuration backups left in `/cf/conf/backup/`.
- **Refused before the first change** (`--check` reports it too): `/var/log`, `/var/log/nginx` or the directory of `context.log` is a symlink; `context.log` has several hard links; `/cf/conf/backup` is a symlink or holds a symlink or a file with several hard links (also without `--clean-backups`).
- A failed log emptying, rotated-copy removal or `--clean-backups` removal stops the run with an error and the VM is **not** powered off (a failed removal in step 4 and a failed `pkg clean` only warn).

### Clone requirements

- The default password replacement means a clone needs `PASSWORD`, `PASSWORD_ROOT` or `SSH_PUBLIC_KEY` in the OpenNebula context; otherwise only a password reset at the console is left. The password is never stored. If a step after the replacement fails, run again with `--keep-admin-password` (and `--clean-backups` / `--no-poweroff` if they were used); if the earlier run already wrote `golden-image.manifest`, the repeat keeps `admin_password_reset=yes`; if step 3 or 5 failed before the manifest was written, the repeat records `admin_password_reset=no` although the password was replaced.
- `system/ssh/enable` is not changed: a clone inherits the SSH state of the template. With SSH off on the template a key alone gives no access, add `SSH_ENABLE="YES"` and a firewall rule. With SSH on, an inherited listener can start before the context is applied and stays on until `SSH_ENABLE="NO"` runs; `NO` is skipped after an earlier error in the same run. If the image must not start with SSH, turn it off on the template.
- Addresses of the physical WAN/LAN/OPT roles are not kept in the image (addresses of VLAN, bridge, LAGG and other virtual entries stay; check them): `ContextOnly --early` writes roles, addresses, the WAN gateway and DNS from the context into `config.xml` before pfSense configures the interfaces. Without a readable context CD-ROM the interfaces stay without an address until a context appears.

### Logs and backups

- **Logs are emptied (truncated, not deleted) as the last step:** `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`; rotated copies (`name.N`, `name.NN`, `name.NNN` with an optional `.bz2`, `.gz`, `.xz` or `.zst`) of these logs are deleted, also when the log itself is missing; other names stay. Other logs and rotated copies that are symlinks or have several hard links (and a symlinked `context.log`) are skipped with a warning; a hard-linked `context.log` is refused beforehand. `dmesg.boot` is not touched.
- **Configuration backups stay by default.** `/cf/conf/backup/` holds older `config.xml` revisions, including the copy that step 2 (`ChangePassTool`) makes with the template's old admin password hash, and old addresses and keys. Use `--clean-backups` to delete them; subdirectories are skipped. pfSense creates new backups as soon as the clone's configuration changes.
- **What stays in a clone anyway:** entries written after the log emptying (the shutdown lines of `system.log` and `auth.log`, the shutdown record of `utx.log`, daemon output in between); `golden-image.manifest` (needed by `--verify-clone`); `dhcp.cleanup.done`; the package install date; the dates of the pool and boot environment (`zpool history`, `bectl list`) and the timestamps of the installed files. Left untouched in the stopped image and cleared or rewritten on the clone's first boot: `webgui.cert.installed`, `sshkeys.installed`, `/var/run/pfcontext.cert.hold`, the lock files and `/var/log/dmesg.boot`. If the image must have no such log entries, empty the logs again on the stopped image.

### Exit codes and checking a clone

| Code | Meaning |
| --- | --- |
| `0` | Ok (also the help). |
| `1` | A check or step failed, or a package transaction was found at the start or under the locks. After any failure after step 2 (`config.xml`, manifest, "cleanup incomplete", shutdown) the admin password is already replaced. |
| `2` | Invalid arguments. |
| `130` | Interrupted by SIGINT/SIGTERM during `--all`; locks and the temporary directory are released (after step 2 the admin password is already replaced). |
| `75` | A pfcontext run or a package transaction became active after the checks, or a lock is held. |

On a deployed VM, `pfcontext-golden-image --verify-clone` (read-only) compares the certificate of `config.xml` and the SSH host key files that are present with the manifest (a missing key file is skipped), and checks the installation records, failed, retry and in-flight events in the queue, duplicated interface roles, whether `/var/run/pfcontext.cert.hold` is absent, and whether `firstboot` exists (a warning if not); a key absent from the manifest or from disk is skipped. It does not check the key the running `sshd` serves, addresses, routes or a clean application of the context. Compare `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` between clones.

What was checked on pfSense: [RELEASE_NOTES.md](../RELEASE_NOTES.md#verification).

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

## 5. Build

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

### Package Contents (22 files, `root:wheel`)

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

## 6. Hosts with a modified `/etc/rc.initial`

Only for hosts where an old manual installation modified `/etc/rc.initial`; `pkg-pre-install` warns about old insertions without editing the file.

1. Check and back up:
   ```sh
   grep -E 'contextallrun_started|/etc/context\.d/(ContextOnly|(modules/)?ResizeZfs)' /etc/rc.initial
   cp -p /etc/rc.initial /root/rc.initial.pfcontext.bak
   ```
2. Restore the stock file from the owning package (`pfSense-rc` on CE 2.9.x, `pfSense-base` on older builds), in POSIX `/bin/sh`:
   ```sh
   /bin/sh
   PKG_NV=$(pkg which -q /etc/rc.initial)
   test -n "$PKG_NV" || { echo "ERROR: owner package for /etc/rc.initial not found"; exit 1; }
   PKG_NAME=$(pkg query '%n' "$PKG_NV")

   pkg fetch -y "$PKG_NV" && \
   PKG_TXZ=$(find /var/cache/pkg -maxdepth 1 \( -name "${PKG_NV}.pkg" -o -name "${PKG_NV}~*.pkg" -o -name "${PKG_NV}.txz" -o -name "${PKG_NV}~*.txz" \) | head -n 1) && \
   test -n "$PKG_TXZ" || { echo "ERROR: package archive not found"; exit 1; }

   RC_MEMBER=$(tar -tf "$PKG_TXZ" | grep -E '^(\.?/)?etc/rc\.initial$' | head -n 1) && \
   test -n "$RC_MEMBER" || { echo "ERROR: etc/rc.initial not found in $PKG_TXZ"; exit 1; }
   STOCK_TMP=$(mktemp /tmp/rc.initial.stock.XXXXXX) && \
   test -n "$STOCK_TMP" || { echo "ERROR: mktemp failed"; exit 1; }

   tar -xOf "$PKG_TXZ" "$RC_MEMBER" > "$STOCK_TMP" && \
   test -s "$STOCK_TMP" && \
   sh -n "$STOCK_TMP" && \
   ! grep -qE 'contextallrun_started|/etc/context\.d/(ContextOnly|(modules/)?ResizeZfs)' "$STOCK_TMP" && \
   install -m 0755 -o root -g wheel "$STOCK_TMP" /etc/rc.initial && \
   rm -f "$STOCK_TMP" && \
   pkg check -s "$PKG_NAME" || { echo "ERROR: failed restoring stock /etc/rc.initial"; rm -f "$STOCK_TMP"; exit 1; }
   ```
   Offline VM: use only an archive matching `cat /etc/version`.
3. Install `pfcontext` (section 2). On an already initialized VM make sure `/etc/context.d/firstboot` exists (`touch /etc/context.d/firstboot`).

## 7. Diagnostics

### Recovery states

| Condition | Behaviour | Operator action |
| --- | --- | --- |
| GPT `[MODIFIED]` (`ResizeZfs`) | No `gpart commit` or `gpart undo`; expansion stops. | Inspect the pending `gpart` transaction manually. |
| `resize.failed.*` | Kept for diagnosis (the 5 newest); does not block later runs. | Read the reason in the record and `context.log`; check the disk and pool. |
| Early boot: ambiguous interface match | `config.xml` unchanged, boot continues (`RES:SKIPPED`); pfSense may ask for interface assignment. | Assign interfaces on the console by MAC address; compare with `/cf/conf/backup/`. |
| Early boot: context disk unusable | Assignments of missing NICs are kept; device names are corrected where possible. | Check that the context CD-ROM is attached. |
| Default route changed without a confirmed owner | The route is not restored automatically; the network snapshot stays under `/tmp/pfctx_net.*` (its path is logged only on signal or rollback errors). | Check the routing table and interface config manually. |

### Log format (`/var/log/context.log`)

All modules log via `pfctx_log` (`modules/lock.sh`) with secret redaction (passwords, hashes, SSH keys):

```text
YYYY-MM-DD HH:MM:SS [LEVEL] [pfcontext:VERSION] [PID:...] [RUN:RUN_ID] [SRC:EVENT_SOURCE] [MODULE] [RES:RESULT] [RC:CODE] message
```

| Field | Values |
| --- | --- |
| `LEVEL` | `INFO`, `WARN`, `ERROR`, `DEBUG` (`PFCTX_LOG_DEBUG=1`) |
| `SRC` | `early-boot`, `boot`, `cdrom`, `ifattach`, `ifdetach`, `devd_geom`, `cron`, `queue_runner`, `rc.d`, `net_change`, `deferred`, `manual`, `golden-image` |
| `RES` | `OK`, `CHANGED`, `UNCHANGED`, `SKIPPED`, `ERROR`, `PARTIAL`, `RECOVERED`, `DEFERRED` |

### Rotation (`newsyslog`)

`/usr/local/etc/newsyslog.conf.d/pfcontext.conf` is synced to `/var/etc/newsyslog.conf.d/pfcontext.conf` by `pkg-post-install` and `rc.d/pfcontext.sh` (works with `/var` on a RAM disk):

```text
/var/log/context.log   root:wheel     640   7      1024  *     JBCN
```

`640` (`root:wheel`), 7 archives, rotation at `1024 KiB`, `J` (`bzip2`), `B` (no rollover banner), `C` (create), `N` (no `syslogd` signal).

### Commands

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
