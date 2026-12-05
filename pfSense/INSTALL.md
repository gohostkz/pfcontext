# pfcontext — Build, Install, Upgrade & Diagnostics

Native FreeBSD `pkg(8)` package and local `pkg repo` for OpenNebula contextualization on pfSense.

## Targets

| pfSense | ABI | Build directory | Status |
| --- | --- | --- | --- |
| CE 2.9.x | `FreeBSD:16:amd64` | `dist/pfsense-2.9-freebsd16/` | Checked on CE 2.9.2: NIC changes and reboot (0.4.33–0.4.37), clean installation (0.4.37–0.4.40), upgrade (up to 0.4.40), `WAN_IF`/`LAN_IF` (0.4.45, 0.5.03), early network context and golden image (0.5.02, 0.5.04); details in the golden image section and in `RELEASE_NOTES.md` |

CE 2.8.x is not supported. `build-package.sh` can still produce `dist/pfsense-2.8-freebsd15/` (`--target all` is its default), but that package is not published or tested on pfSense.

## Lifecycle & Safety Model

```mermaid
flowchart LR
    A["pkg install / upgrade"] --> B["pkg-pre-install\nSet pfcontext.pkg.busy\nWait for active locks"]
    B --> C["Install 22 files\n(root:wheel)"]
    C --> D["pkg-post-install\nSync newsyslog, migrate legacy cron.pkgsave\nRefresh cron, schedule devd reload"]
    D --> E["queue-runner.sh (via cron)\nRestart devd outside pkg reaper"]
```

| Area | Guarantee |
| --- | --- |
| `/etc/rc.initial` | Never modified or packaged; boot runs once via `/usr/local/etc/rc.d/pfcontext.sh` (non-blocking, no daemon). |
| Preserved on install / upgrade / delete | `/cf/conf/config.xml`, `/cf/conf/backup/*`, `/var/log/context.log*`, `/var/run/pfcontext*.lock`, network config, `/root/.ssh/authorized_keys`, `/etc/context.d/firstboot`. |
| Concurrency | `pkg-pre-install` / `pkg-pre-deinstall` set `/var/run/pfcontext.pkg.busy` (boot + PID + start time) and wait for `pfcontext.lock`, `pfcontext.resize.lock`, `pfcontext.boot.lock`, `pfcontext.boot.lock.worker`. |
| `devd` & `cron` | Hooks verify PID ownership (PID-reuse safe), refresh `cron` (`touch /etc/cron.d` + `SIGHUP`), and avoid `PROC_REAP_KILL`: `install`/`upgrade` schedules `/sbin/devd -q -f /etc/pfSense-devd.conf` via `/var/run/pfcontext.devd.reload`; after `pkg delete`, restart `devd` manually (`pkill -TERM -x devd; /sbin/devd -q -f /etc/pfSense-devd.conf`). |
| Legacy `context.pkgsave` | Purely legacy `/etc/cron.d/context.pkgsave` is archived to `/var/backups/pfcontext/`; mixed files are backed up there and legacy lines commented out (do not edit concurrently with `pkg`). |
| Early boot hook | `install`/`upgrade` adds two marked lines to `/etc/rc.custom_boot_early` (before pfSense reads `config.xml`): `iface-remap.sh` (corrects device names and removes assignments of NICs removed while the VM was off) and `ContextOnly --early` (writes the network from the context into `config.xml`: roles, addresses, the WAN gateway, DNS servers, the host name and the `blockpriv`/`blockbogons` flags of the WAN; no live change, no password, no services; see [CONTEXT.md](CONTEXT.md)). Existing content is kept, an upgrade from 0.5.01 adds the second line, and `pkg delete` removes only these lines. A disabled, non-`/bin/sh` or symlinked file is left unchanged with a warning. Persistence across pfSense upgrades is not tested. |
| One-time DHCP cleanup | A fresh installation (not an upgrade) requests it once; within a minute after boot `queue-runner.sh` removes the LAN DHCP server if its pool is the installer default `192.168.1.100`–`192.168.1.199`, and the DHCPv6 server with its router advertisements if the pool is `::1000`–`::2000` in `assist` mode. Marker `/etc/context.d/dhcp.cleanup.done` prevents repeats, also after reinstall. |
| Web GUI certificate | A fresh installation remembers the current certificate. After the next boot, if it is still in use and is a pfSense `GUI default` certificate, it is replaced by a new one, the old one is deleted when unused and the web GUI restarts. Prepare an image by installing the package and powering off **without rebooting**; a reboot before the snapshot renews the certificate on the image itself, and all clones then share it. |
| SSH host keys | Remembered by a fresh installation and replaced by a separate one-time job of the queue after the next boot: keys unchanged since the installation, and keys of a type that did not exist then but was created before that boot. All new keys are generated before an old one is overwritten; a reload of the running `sshd` is requested (it does not enable the service). Marker `/etc/context.d/sshkeys.installed`. |
| Safe delete with `PFCTL=NO` | Removes `/var/run/pfctlcontext.pid` **without** calling `pfctl -e`, keeping admin access intact. Check rules before re-enabling `pf` or rebooting. |

---

## 1. Build Packages & Local Repositories

Ready packages of the current version are in [`packages/`](../packages/). After building a new version, replace them there with a file named `pfcontext-<VERSION>-freebsd16.pkg`, and regenerate `packages/SHA256SUMS`.

Requires a real FreeBSD `pkg(8)` binary (`pkg` / `pkg-static` with `create` and `repo`). Simulated builds are rejected.

```sh
./build-package.sh --target ce29
```

| Option / Variable | Default | Description |
| --- | --- | --- |
| `--target <all\|ce28\|ce29\|custom>` | `all` | Target ABI(s) to build. |
| `--src-dir <DIR>` | script dir | Source directory (`etc/`, `usr/`, `pkg/`). |
| `--out-dir <DIR>` | `./dist` | Artifact output directory. |
| `--no-repo` | off | Build only `.pkg` and `.sha256` without `repo/`. |
| `PFCTX_PKG_BIN=/path/to/pkg` | auto | Explicit path to FreeBSD `pkg` binary. |
| `PFCTX_REPO_KEEP_OLD=1` | `0` | Keep older `.pkg` archives in `repo/` for rollback. |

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

---

## 2. Install, Upgrade, Reinstall, Remove & Rollback

### Operations Summary

| Action | Command on pfSense (`root`) |
| --- | --- |
| Install (local repo) | `pkg update -f -r pfcontext-local && pkg install -y pfcontext` |
| Install (direct `.pkg`, `xmlstarlet` present) | `pkg add /root/pfcontext-repo/pfcontext-<VERSION>.pkg` (replace `<VERSION>` by the version) |
| Upgrade (e.g. `0.4.29` → `0.5.04`) | `pkg update -f -r pfcontext-local && pkg upgrade -y pfcontext` |
| Reinstall (restore 22 files) | `pkg install -f -y pfcontext` |
| Remove | `pkg delete -y pfcontext` |
| Rollback (archive, same ABI) | `pkg add -f /path/to/pfcontext-<OLD_VERSION>.pkg` |
| Rollback (local repo) | `pkg update -f -r pfcontext-local && pkg install -f -y -r pfcontext-local pfcontext-<OLD_VERSION>` |

> [!IMPORTANT]
> **Behaviour change in `0.4.35`–`0.4.36`:** an early boot script changes `config.xml` before pfSense checks interfaces. It corrects device names and can remove the `optN` assignment of a NIC removed while the VM was off; see [CONTEXT.md](CONTEXT.md#3-network-interfaces) for the exact conditions. Automatic OPT numbers are bound to the NIC MAC address since `0.4.34`. Take a VM snapshot before upgrading.

> [!IMPORTANT]
> **Behaviour change in `0.4.29`:** unset or empty `PFCTL` in `context.sh` no longer disables `pf`. Set `PFCTL="NO"` explicitly to disable it. An existing `PFCTL=NO` marker (`/var/run/pfctlcontext.pid`) stays active until `PFCTL="YES"` or reboot.

### Local Repository Setup

Enable SSH on pfSense (`System -> Advanced -> Enable Secure Shell`) and ensure `xmlstarlet` is available (or run `pkg install -y xmlstarlet`).

```sh
TARGET_DIR="dist/pfsense-2.9-freebsd16"
VERSION=0.5.04   # the version to install

# 1. Copy the new repo next to the current one and verify the checksum
ssh root@host "rm -rf /root/pfcontext-repo.new && mkdir -p /root/pfcontext-repo.new"
scp -r "${TARGET_DIR}/repo/." root@host:/root/pfcontext-repo.new/
scp "${TARGET_DIR}/pfcontext-${VERSION}.pkg.sha256" root@host:/root/pfcontext-repo.new/
ssh root@host "cd /root/pfcontext-repo.new && sha256sum -c pfcontext-${VERSION}.pkg.sha256"
# FreeBSD without sha256sum:
# sha256 -c "$(awk '{print $1}' pfcontext-${VERSION}.pkg.sha256)" pfcontext-${VERSION}.pkg
# Switch only after the check passed; the previous repo stays as /root/pfcontext-repo.old for a rollback
ssh root@host '[ ! -d /root/pfcontext-repo ] || mv /root/pfcontext-repo /root/pfcontext-repo.old; mv /root/pfcontext-repo.new /root/pfcontext-repo'

# 2. Register repo (do not edit stock pfSense.conf)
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

- **Disable local repo:** `rm -f /usr/local/etc/pkg/repos/pfcontext-local.conf`.
- **Verify after rollback/upgrade:** `pkg info pfcontext && cat /etc/context.d/VERSION`.

### Golden image (VM template)

Two separate steps on the template VM, as `root`, from the console or SSH.

**1. Install the package** (a reinstall is needed if the template was rebooted after an earlier installation; an upgrade does not record the certificate):

```sh
pkg delete -y pfcontext     # skip if not installed
pkg install -y xmlstarlet
VERSION=0.5.04   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

**2. Prepare the image** with `pfcontext-golden-image` (part of the package; no arguments prints the help):

```sh
pfcontext-golden-image --check    # read-only readiness report
pfcontext-golden-image --all      # full preparation, then power off
```

`--all` does the following, in this order: checks, a summary and a confirmation (type `RESET`, or `YES` with `--keep-admin-password`; without a terminal add `--yes`), then the run and resize locks; replaces the `admin` password with an unstored random one; clears the `admin` SSH keys, anonymizes `revision/username` and `revision/description`, resets a disabled SNMP community to `public`, and removes what a clone must get from the context instead: on physical WAN/LAN/OPT roles the IPv4/IPv6 addresses and gateways (`ipaddr`, `subnet`, `gateway`, `ipaddrv6`, `subnetv6`, `gatewayv6`, also `dhcp`/`dhcp6`) and `spoofmac`, all `gateways/gateway_item` and `defaultgw4/6`, `staticroutes/route` and `system/dnsserver` (one atomic `config.xml` commit, only if something changes; the roles keep `if`, `descr` and `enable`, so pfSense treats them as IPv4/IPv6 "None"); removes `/root/.ssh/authorized_keys` and the pfcontext one-time state (`firstboot`, `net.pid`, the apply and DNS markers, the event queue), the root shell history and the pkg cache; writes `/etc/context.d/golden-image.manifest` (`0600`; the version, the date, SHA-256 of the certificate and SSH public keys, `admin_password_reset`); as the very last steps (0.5.04) deletes, with `--clean-backups`, the configuration backups and then empties the logs (see below); releases the locks and runs `shutdown -p now`.

| Option (only with `--all`) | Effect |
| --- | --- |
| `--keep-admin-password` | Do not change the admin password. Clones without `PASSWORD` in the context keep the template password. |
| `--clean-backups` | Also delete the configuration backups next to `config.xml` (`/cf/conf/backup/config-*.xml`, `backup.cache` and the `config.xml.*` copies of pfcontext). Without it they stay in the image (see below). |
| `--no-poweroff` | Do not power off; run `shutdown -p now` yourself, without a reboot. |
| `--dry-run` | Show the plan and the warnings, change nothing. |
| `--yes` | Do not ask for confirmation (needed without a terminal). |

- **The default replaces the admin password.** A clone then needs `PASSWORD`, `PASSWORD_ROOT` or `SSH_PUBLIC_KEY` from the OpenNebula context (`PASSWORD_BASE64`, `CRYPTED_PASSWORD*` and `USERNAME` are not supported and are ignored); otherwise only a password reset at the console is left. The script does not change `system/ssh/enable`: a clone inherits the SSH state of the template. With SSH off on the template a key alone gives no access, add `SSH_ENABLE="YES"` (and a reachable path and firewall rule); if SSH was on, an inherited listener can start before the context is applied and stays on until `SSH_ENABLE="NO"` runs, which is skipped after an error earlier in the same run. The password is never stored. If a step after the replacement fails, run again with `--keep-admin-password` (and with `--clean-backups` / `--no-poweroff` if they were used).
- **What is checked, and refused with an error, before any change:** the installation marker `/var/run/pfcontext.cert.hold` (it disappears on a reboot), the web GUI certificate and the SSH host keys against the installation records, a `GUI default` certificate, no other user than `admin`, no CA, CRL, extra certificate, enabled SNMP, or secret-like elements (VPN keys, pre-shared keys, bind passwords, tokens). Secrets are never removed automatically; the report lists only their XML paths. If the template was rebooted, reinstall the package (step 1).
- **Addresses and routes are not kept in the image.** On boot of a clone, `ContextOnly --early` writes roles, addresses, `WANGW` and DNS from the context into `config.xml` before pfSense configures the interfaces, so the first console menu already shows the context addresses. Without a context (or a late CD-ROM) the interfaces come up without an address and the boot service applies the context later. The run is refused, with paths and no values, for PPP-type interfaces, `gateway_group`, a firewall rule with a gateway, virtual IPs, an enabled DHCP server and an enabled DHCPv6 server or Router Advertisements; `--check` only warns about NAT rules, aliases, static maps, host overrides and VLAN/bridge/LAGG entries that can hold addresses. VLAN, bridge, LAGG and tunnel roles are not changed. Older addresses stay in `/cf/conf/backup/` unless `--clean-backups` is used.
- **Logs are emptied (0.5.04).** The last step of `--all` empties (truncates, does not delete) `/var/log/context.log`, every `/var/log/*.log` (system, auth, filter, gateways, resolver, ntpd, dhcpd and the others), `/var/log/nginx/*.log`, `userlog`, and the login records `utx.log` and `utx.lastlogin`, and deletes rotated copies (see below). The final `Golden image prepared` line of `context.log` is written before the log is emptied, so the context log of the image is empty (unless a later line is written, see below). Rotated copies are only `name.N`, `name.NN`, `name.NNN` (digits) with an optional `.bz2`, `.gz`, `.xz` or `.zst`, also when the log itself is missing; names such as `system.log.manual.gz` or `system.log.1.notes` are kept. The emptying happens before the shutdown, so entries written later stay in the image: the `power-down by root` line, the shutdown record of `utx.log` and whatever the running daemons append in between (syslogd, nginx). If the image must have no such entries, empty the logs again on the stopped image. Symbolic links and files with several hard links are skipped with a warning. Before the first change (the plain `--check` reports it too) the run is refused when `/var/log`, `/var/log/nginx` or the directory of the context log is a symlink, when `context.log` has several hard links, when `/cf/conf/backup` is a symlink or holds a symlink or a file with several hard links (a symlinked `backup/` or a link inside it is refused also without `--clean-backups`; pfSense writes its backups there at the password step, whether or not `--clean-backups` is used); a failed emptying or removal stops the run with an error and the VM is **not** powered off. A repeat with `--keep-admin-password` keeps `admin_password_reset=yes` of the earlier manifest, so `--verify-clone` still reports the need for `PASSWORD` or a key. `dmesg.boot` is not touched (the next boot rewrites it).
- **Configuration backups stay by default.** `/cf/conf/backup/` holds the older `config.xml` revisions, including the backup that `ChangePassTool` makes of the template's old admin password hash, and the old addresses and keys. Without `--clean-backups` the run only prints a note and leaves them; a clone then carries the template history. With `--clean-backups` the files named in the options table are deleted after the last write to `config.xml` (subdirectories are skipped; a symlink in `backup/` is refused before the first change, a failed removal stops the run before the power-off); pfSense creates new backups as soon as the clone's configuration changes. `--check` warns about the backups either way.
- **What stays in a clone anyway:** `/etc/context.d/golden-image.manifest` (needed by `--verify-clone`: the version, the date of the preparation, certificate and key checksums, `admin_password_reset`); the marker `/etc/context.d/dhcp.cleanup.done`; the package install date in `pkg info pfcontext` and `/var/db/pkg`; the file dates of the installed files and of the pool and boot environment (`zpool history`, `bectl list`). `/tmp` and `/var/run` are rebuilt at boot. Not removed: the installation records (`webgui.cert.installed`, `sshkeys.installed`, which the clone's first boot deletes itself), the lock files and `/var/log/dmesg.boot`.
- Take the image after the power-off. **Do not boot the template again** before that: the first boot replaces the web GUI certificate and the SSH host keys, and all clones would share the new ones. If it was booted, repeat both steps.
- **Exit codes of `pfcontext-golden-image`:** `0` ok (also the help); `1` a check or step failed (also a package transaction found at the start; after "cleanup incomplete" the admin password may already be replaced); `2` invalid arguments; `75` a pfcontext run or a package transaction became active after the checks, or a lock is held.
- Check a deployed VM: `pfcontext-golden-image --verify-clone` (read-only) compares the certificate of `config.xml` and the SSH host key files that are present with the manifest (a key file that is missing is skipped), and checks the installation records, the event queue and the interface roles. It does not check the key the running `sshd` serves or the network; check them separately. Also compare `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` between clones.
- Checked on CE 2.9.2 with 0.5.02 (one template, two clones): `--all`, the address-free image and the clone start. Checked on CE 2.9.2 with 0.5.04 (one template prepared with `--all`, one clone, snapshot and console): the clone got its network from the context (WAN and LAN addresses, gateway, DNS), replaced the web GUI certificate, created its own SSH host keys, and `--verify-clone` passed; no template revisions in `/cf/conf/backup/` (only the copy of the prepared image and the clone's own), and the logs start at the clone start (no lines of the template's installation, login or password change). What stayed: the three shutdown lines of `system.log` and `auth.log`, the shutdown record of `utx.log`, the manifest, `dhcp.cleanup.done`, the install date of the package and the pool history (a clone of a 0.5.03 image still carried the template's logs and all its backups). Not checked on a template: the 0.5.03 role conflicts. On CE 2.9.2 the certificate replacement passed (`0.4.40`); the SSH host key replacement (`0.4.41`) is logged as done on a 0.5.02 clone (`rsa`, `ed25519`), but the served fingerprints and a comparison between two clones are not verified.

### Keep the current certificate and SSH host keys (one-time)

A fresh installation replaces the web GUI certificate and the SSH host keys after the next boot. To keep them on a particular VM, delete the installation records **before that boot** (delete only one record to keep only that item):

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

- Until the reboot nothing is replaced: `/var/run/pfcontext.cert.hold` blocks it and is cleared at boot; leave it in place.
- The effect lasts until pfcontext is removed and installed again; after a new installation delete the records again.
- The DHCP cleanup and context settings are not affected.
- **Do not do this on a template VM:** all clones would share the same private keys.
- A certificate whose description does not start with `GUI default` is kept without these steps.
- Already replaced: the previous certificate can be returned from **Diagnostics > Backup & Restore > Config History**. This restores the **whole configuration** of that revision, so review the other changes first. Not verified.
- Skipping the replacement this way has not been tested on pfSense.
- Replaced SSH host keys cannot be returned from the configuration history.

---

## 3. Migrate Legacy Manual Installations (`/etc/rc.initial`)

Old manual installs modified `/etc/rc.initial` and added `@reboot ... sleep 180` to `/etc/cron.d/context`. `pkg-pre-install` warns about old insertions without editing `/etc/rc.initial`.

1. **Check and back up `/etc/rc.initial`:**
   ```sh
   grep -E 'contextallrun_started|/etc/context\.d/(ContextOnly|(modules/)?ResizeZfs)' /etc/rc.initial
   cp -p /etc/rc.initial /root/rc.initial.pfcontext.bak
   ```
2. **Restore stock `/etc/rc.initial`** from the exact owning package (`pfSense-rc` on CE 2.9.x, or `pfSense-base` on older builds; run in POSIX `/bin/sh`):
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
   *(Offline VM: copy `/etc/rc.initial` only from an archive matching `cat /etc/version`.)*
3. **Install `pfcontext`** (section 2). On an already initialized VM, ensure `/etc/context.d/firstboot` exists (`touch /etc/context.d/firstboot`).

---

## 4. Diagnostics, Logging & `newsyslog`

### Fail-Closed Recovery States

| Condition | Behaviour | Operator action |
| --- | --- | --- |
| GPT `[MODIFIED]` (`ResizeZfs`) | Neither `gpart commit` nor `gpart undo` is executed; expansion stops. *(On CE 2.9.2 online growth showed `modified=false` and expanded; visible `[MODIFIED]` is `NOT_TESTED`.)* | Inspect pending `gpart` transaction manually before committing/undoing. |
| `resize.failed.*` | Kept for diagnosis (the 5 newest). It does not block later runs; a new disk event or a manual run checks the disk again. | Read the reason in the record and `context.log`; check the disk and pool state. |
| Early boot: ambiguous interface match (`iface-remap`) | `config.xml` is left unchanged and the boot continues (`RES:SKIPPED` with the reason); pfSense may ask for interface assignment on the console. | Assign interfaces on the console, matching them by MAC address; compare with `/cf/conf/backup/`. |
| Early boot: context disk unusable (`iface-remap`) | Assignments of missing NICs are kept; device names are still corrected where possible. | Check that the context CD-ROM is attached and lists the VM NICs. |
| Default route changed without confirmed owner | Route is not auto-restored; log prints saved network snapshot path (`NOT_TESTED` natively). | Check live routing table and interface config manually. |

### Unified Log Format (`/var/log/context.log`)

All modules log via `pfctx_log` (`modules/lock.sh`) with multi-line filtering and secret redaction (passwords, bcrypt hashes, SSH keys):

```text
YYYY-MM-DD HH:MM:SS [LEVEL] [pfcontext:VERSION] [PID:...] [RUN:RUN_ID] [SRC:EVENT_SOURCE] [MODULE] [RES:RESULT] [RC:CODE] message
```

| Field | Values |
| --- | --- |
| `LEVEL` | `INFO`, `WARN`, `ERROR`, `DEBUG` (`PFCTX_LOG_DEBUG=1`) |
| `SRC` | `early-boot`, `boot`, `cdrom`, `ifattach`, `ifdetach`, `devd_geom`, `cron`, `queue_runner`, `rc.d`, `net_change`, `deferred`, `manual`, `golden-image` |
| `RES` | `OK`, `CHANGED`, `UNCHANGED`, `SKIPPED`, `ERROR`, `PARTIAL`, `RECOVERED`, `DEFERRED` |

### Log Rotation (`newsyslog`)

Template `/usr/local/etc/newsyslog.conf.d/pfcontext.conf` is synced to `/var/etc/newsyslog.conf.d/pfcontext.conf` by `pkg-post-install` and `rc.d/pfcontext.sh` (works with `/var` on RAM disk):

```text
/var/log/context.log   root:wheel     640   7      1024  *     JBCN
```

- `640` (`root:wheel`), `7` archives × `1024 KiB`, `J` (`bzip2`), `B` (no rollover banner), `C` (create on `-C`), `N` (no `syslogd` signal).

### Diagnostic Commands

```sh
pkg info -l pfcontext
/usr/local/etc/rc.d/pfcontext.sh status
tail -n 100 /var/log/context.log
grep iface-remap /var/log/context.log
cat /etc/rc.custom_boot_early
newsyslog -n -v -f /var/etc/newsyslog.conf.d/pfcontext.conf
newsyslog -n -v /var/log/context.log
ls -la /var/run/pfcontext.* /var/run/pfcontext.events/ /etc/context.d/firstboot
pgrep -lf devd && pgrep -lf cron
PFCTX_LOG_DEBUG=1 /etc/context.d/ContextOnly
```
