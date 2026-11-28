# Installing, upgrading and maintaining the pfcontext package on pfSense (CE 2.8.x / FreeBSD 15 and CE 2.9.x / FreeBSD 16)

Since version `0.4.15` the project is distributed as a native FreeBSD `pkg(8)` package (`pfcontext-<VERSION>.pkg`) and a local `pkg repo`, built **separately** for each target ABI:
- **pfSense CE 2.8.x** (`FreeBSD:15:amd64`) → `dist/pfsense-2.8-freebsd15/`;
- **pfSense CE 2.9.x** (`FreeBSD:16:amd64`) → `dist/pfsense-2.9-freebsd16/`.

Packaging and lifecycle guarantees:
- `/etc/rc.initial` is **not modified** and is not part of the package;
- start-up at OS boot is handled by the native service `/usr/local/etc/rc.d/pfcontext.sh` (once per boot, without blocking `rc.bootup` and without a permanent daemon);
- rotation of `/var/log/context.log` is configured natively through `/usr/local/etc/newsyslog.conf.d/pfcontext.conf`;
- installing, upgrading and removing through `pkg` **do not change** `/cf/conf/config.xml`, the backups `/cf/conf/backup/*`, the log `/var/log/context.log` and its rotated archives `/var/log/context.log.*`, lock files (`/var/run/pfcontext*.lock`), network settings, SSH keys (`/root/.ssh/authorized_keys`) or the `/etc/context.d/firstboot` marker;
- `pkg-pre-install` / `pkg-pre-deinstall` coordinate with `ContextOnly`, `ResizeZfs`, `queue-runner.sh` and `pfctl_off` through `/var/run/pfcontext.pkg.busy` (checking the boot, name and start time of the `pkg` process) and wait for active locks (`pfcontext.lock`, `pfcontext.resize.lock`, `pfcontext.boot.lock`, `pfcontext.boot.lock.worker`) to be released without deleting lock files;
- `pkg-post-install` archives a purely legacy `/etc/cron.d/context.pkgsave` to `/var/backups/pfcontext/`. For a mixed file it stores a byte-for-byte backup there and comments out the recognized legacy commands while keeping user lines; ambiguous commands are left for manual review. Do not edit `context.pkgsave` while installing: external editors do not share the hook's lock;
- `pkg-post-install` / `pkg-post-deinstall` verify process ownership before sending signals (protection against PID reuse), refresh `cron` (`touch /etc/cron.d` + `SIGHUP`) and account for the FreeBSD `pkg(8)` process reaper (`PROC_REAP_KILL`): inside `pkg install`/`pkg upgrade` the `devd` restart (`/sbin/devd -q -f /etc/pfSense-devd.conf`, without `SIGHUP`) is safely scheduled through `/var/run/pfcontext.devd.reload` and performed by `queue-runner.sh` from `cron` (outside the `pkg` reaper); during `pkg delete` the running `devd` is not terminated inside the hook (after `pkg delete` finishes, run `pkill -TERM -x devd; /sbin/devd -q -f /etc/pfSense-devd.conf`).

---

## 1. Building packages and local repositories

A compatible FreeBSD `pkg(8)` binary is required (`pkg` / `pkg-static` supporting `pkg create` and `pkg repo`, or a path in `PFCTX_PKG_BIN`). Simulated builds are not supported.

```sh
./build-package.sh
```

Options:
- `--target <all|ce28|ce29|custom>` — build target (`all` by default: both `ce28` and `ce29`);
- `--src-dir <DIR>` — source directory (default: the script's directory);
- `--out-dir <DIR>` — artifact directory (default: `./dist`);
- `--no-repo` — build only `.pkg` and `.sha256`, without the `repo/` directory;
- `PFCTX_PKG_BIN=/path/to/pkg` — explicit path to the `pkg` binary;
- `PFCTX_REPO_KEEP_OLD=1` — keep previous `.pkg` files in `repo/` for rollback.

Build artifacts in `dist/`:
- `dist/SHA256SUMS` — combined checksum file for both builds;
- `dist/pfsense-2.8-freebsd15/`: `pfcontext-<VERSION>.pkg`, `pfcontext-<VERSION>.pkg.sha256`, `repo/` (`FreeBSD:15:amd64`);
- `dist/pfsense-2.9-freebsd16/`: `pfcontext-<VERSION>.pkg`, `pfcontext-<VERSION>.pkg.sha256`, `repo/` (`FreeBSD:16:amd64`).

The package contains exactly **16 files** (owner `root:wheel`):
- executables (`0755`): `/usr/local/etc/rc.d/pfcontext.sh`, `/etc/context.d/ContextOnly`, `/etc/context.d/modules/ResizeZfs`, `/etc/context.d/modules/pfctl_off`, `/etc/context.d/modules/queue-runner.sh`, `/etc/phpshellsessions/ChangePassTool`;
- modules, version and configuration (`0644`): `/etc/context.d/VERSION`, `/etc/context.d/modules/{lock,net-state,pfctl,sync-conf,reload-iface,addsshkey}.sh`, `/etc/cron.d/context`, `/etc/devd/context.conf`, `/usr/local/etc/newsyslog.conf.d/pfcontext.conf`.

Check before publishing:
```sh
(cd dist && sha256sum -c SHA256SUMS)
pkg info -F dist/pfsense-2.8-freebsd15/pfcontext-<VERSION>.pkg
pkg info -F dist/pfsense-2.9-freebsd16/pfcontext-<VERSION>.pkg
pkg info -l -F dist/pfsense-2.8-freebsd15/pfcontext-<VERSION>.pkg
```

---

## 2. First installation from a local `pkg` repository

Choose the build directory for your pfSense version (`TARGET_DIR=dist/pfsense-2.8-freebsd15` for **CE 2.8.x** or `TARGET_DIR=dist/pfsense-2.9-freebsd16` for **CE 2.9.x**):

1. Enable SSH on the target pfSense (`System -> Advanced -> Enable Secure Shell`) and make sure a repository providing the `xmlstarlet` dependency is reachable (or install it with `pkg install -y xmlstarlet`).
2. Copy the chosen repository to `/root/pfcontext-repo` on pfSense and verify the checksum:
   ```sh
   TARGET_DIR="dist/pfsense-2.8-freebsd15"   # or dist/pfsense-2.9-freebsd16 for CE 2.9.x
   ssh root@host "rm -rf /root/pfcontext-repo && mkdir -p /root/pfcontext-repo"
   scp -r "${TARGET_DIR}/repo/." root@host:/root/pfcontext-repo/
   scp "${TARGET_DIR}/pfcontext-<VERSION>.pkg.sha256" root@host:/root/pfcontext-repo/
   ssh root@host "cd /root/pfcontext-repo && sha256sum -c pfcontext-<VERSION>.pkg.sha256"
   ```
   *(On FreeBSD without `sha256sum`: `sha256 -c "$(awk '{print $1}' pfcontext-<VERSION>.pkg.sha256)" pfcontext-<VERSION>.pkg`.)*
3. Register the local repository in a separate file under `/usr/local/etc/pkg/repos/` (**without editing** the stock `pfSense.conf`):
   ```sh
   ssh root@host 'cat > /usr/local/etc/pkg/repos/pfcontext-local.conf << "EOF"
pfcontext-local: {
  url: "file:///root/pfcontext-repo",
  enabled: yes,
  mirror_type: "none"
}
EOF'
   ```
4. Force-refresh the local repository catalogue (`-f`) and install the package (`xmlstarlet` is pulled in if missing; the hook refreshes `cron` and, inside `pkg`, schedules the `devd` restart through the once-a-minute handler):
   ```sh
   ssh root@host "pkg update -f -r pfcontext-local && pkg install -y pfcontext"
   ```
   *(Alternative when `xmlstarlet` is already installed: `pkg add /root/pfcontext-repo/pfcontext-<VERSION>.pkg`.)*
5. When **initially** preparing a new VM template (golden image) whose next start must run the `FIRST_BOOT` operations:
   - **Never** mass-delete system logs (`/var/log/*`) or configuration backups (`/cf/conf/backup/*`).
   - If needed, rotate only the contextualization log with the native `newsyslog` (or delete only `/etc/context.d/firstboot` on the template before shutting it down):
     ```sh
     ssh root@host "newsyslog -F /var/log/context.log && rm -f /etc/context.d/firstboot"
     ssh root@host "shutdown -p now"
     ```

---

## 3. Upgrade, reinstall, removal and rollback

### Upgrade (`0.4.28` → `0.4.29`)
> **Behaviour change:** since 0.4.29, if `context.sh` has no `PFCTL` (or it is empty), the state of `pf` is not changed. Previously such a run **disabled** `pf`. If you need `pf` disabled, set `PFCTL="NO"` explicitly. An earlier `PFCTL=NO` (marker `/var/run/pfctlcontext.pid`) stays in effect until `PFCTL="YES"` or a reboot.
1. Copy the current `repo/` for your pfSense version (`pfsense-2.8-freebsd15` or `pfsense-2.9-freebsd16`):
   ```sh
   TARGET_DIR="dist/pfsense-2.8-freebsd15"   # or dist/pfsense-2.9-freebsd16 for CE 2.9.x
   ssh root@host "rm -rf /root/pfcontext-repo && mkdir -p /root/pfcontext-repo"
   scp -r "${TARGET_DIR}/repo/." root@host:/root/pfcontext-repo/
   ```
2. Upgrade only the `pfcontext` package:
   ```sh
   ssh root@host "pkg update -f -r pfcontext-local && pkg upgrade -y pfcontext"
   ```
   `pkg upgrade` updates the `pfcontext` files without running `ContextOnly`/`ResizeZfs` and without changing `config.xml`, the backups `/cf/conf/backup/*`, the logs `/var/log/context.log*`, lock files, the network, SSH keys, `pfctlcontext.pid` or `/etc/context.d/firstboot`. A purely legacy `context.pkgsave` is archived; in a mixed file the recognized old commands are commented out after the original is saved to `/var/backups/pfcontext/`. When running inside `pkg(8)`, the `devd` restart is scheduled through `/var/run/pfcontext.devd.reload` and performed by `queue-runner.sh` on the next one-minute `cron` tick.

### Reinstall (restore package files)
```sh
ssh root@host "pkg install -f -y pfcontext"
```

### Removing the package (including safe removal with `PFCTL=NO`)
```sh
ssh root@host "pkg delete -y pfcontext"
```
- The 16 package files and service markers are removed, including `pfcontext.boot.state`, `contextallrun_started`, the transaction's own `pfcontext.pkg.busy` and `pfcontext.devd.reload`, and the synchronized newsyslog template in `/var/etc`. The lock files `pfcontext*.lock`, `/cf/conf/config.xml`, `/cf/conf/backup/*`, `/var/log/context.log*`, `/etc/context.d/firstboot`, `/root/.ssh/authorized_keys` and `/etc/rc.initial` are **kept**.
- If `PFCTL=NO` mode was active (`/var/run/pfctlcontext.pid`), removal **does not call** `pfctl -e` (administrative access is not cut off), prints a warning and removes the regular file `/var/run/pfctlcontext.pid`. Check the filter rules before enabling `pf` manually or rebooting.
- To disable the local repository completely, delete `/usr/local/etc/pkg/repos/pfcontext-local.conf`.

### Rolling back to a previous version
- From a saved archive of the previous version (same ABI):
  ```sh
  ssh root@host "pkg add -f /path/to/pfcontext-<OLD_VERSION>.pkg"
  ```
- Or from a local repository containing the previous version (rebuilt with `PFCTX_REPO_KEEP_OLD=1`, or a separate directory):
  ```sh
  ssh root@host "pkg update -f -r pfcontext-local && pkg install -f -y -r pfcontext-local pfcontext-<OLD_VERSION>"
  ```
  Verify the version: `ssh root@host "pkg info pfcontext && cat /etc/context.d/VERSION"`.

---

## 4. Migrating old manual installations (safely restoring the stock `/etc/rc.initial`)

Earlier manual installations of `pfcontext` modified `/etc/rc.initial` and added an `@reboot ... sleep 180` job to `/etc/cron.d/context`. When `pfcontext` is installed over such a VM, `pkg-pre-install` warns about the old insertions in `/etc/rc.initial` **without changing** it.

Restore the stock `/etc/rc.initial` **strictly for the installed pfSense version**:

1. Check whether `/etc/rc.initial` contains old `pfcontext` insertions and back it up:
   ```sh
   grep -E 'contextallrun_started|/etc/context\.d/(ContextOnly|(modules/)?ResizeZfs)' /etc/rc.initial
   cp -p /etc/rc.initial /root/rc.initial.pfcontext.bak
   ```
2. Restore the original `/etc/rc.initial` from the stock pfSense package that owns the file (`pfSense-rc` on pfSense CE 2.8.x / 2.9.x; older builds may use `pfSense-base`; run the commands in POSIX `/bin/sh`, because the default interactive shell may be `tcsh`):
   ```sh
   /bin/sh
   PKG_NV=$(pkg which -q /etc/rc.initial)
   test -n "$PKG_NV" || { echo "ERROR: owner package for /etc/rc.initial not found"; exit 1; }
   PKG_NAME=$(pkg query '%n' "$PKG_NV")
   echo "Installed package: $PKG_NV (name=$PKG_NAME, pfSense version: $(cat /etc/version))"

   # Download the package archive into the pkg cache (without reinstalling the whole system)
   pkg fetch -y "$PKG_NV" && \
   PKG_TXZ=$(find /var/cache/pkg -maxdepth 1 \( -name "${PKG_NV}.pkg" -o -name "${PKG_NV}~*.pkg" -o -name "${PKG_NV}.txz" -o -name "${PKG_NV}~*.txz" \) | head -n 1) && \
   test -n "$PKG_TXZ" || { echo "ERROR: package archive not found"; exit 1; }

   # Find the exact path of rc.initial in the archive (including the leading '/' in FreeBSD pkg(8) archives) and extract it to a temporary file
   RC_MEMBER=$(tar -tf "$PKG_TXZ" | grep -E '^(\.?/)?etc/rc\.initial$' | head -n 1) && \
   test -n "$RC_MEMBER" || { echo "ERROR: etc/rc.initial not found in $PKG_TXZ"; exit 1; }
   STOCK_TMP=$(mktemp /tmp/rc.initial.stock.XXXXXX) && \
   test -n "$STOCK_TMP" || { echo "ERROR: mktemp failed"; exit 1; }

   # Check non-emptiness, syntax and absence of old pfcontext insertions BEFORE replacing /etc/rc.initial
   tar -xOf "$PKG_TXZ" "$RC_MEMBER" > "$STOCK_TMP" && \
   test -s "$STOCK_TMP" && \
   sh -n "$STOCK_TMP" && \
   ! grep -qE 'contextallrun_started|/etc/context\.d/(ContextOnly|(modules/)?ResizeZfs)' "$STOCK_TMP" && \
   install -m 0755 -o root -g wheel "$STOCK_TMP" /etc/rc.initial && \
   rm -f "$STOCK_TMP" && \
   pkg check -s "$PKG_NAME" || { echo "ERROR: failed restoring stock /etc/rc.initial"; rm -f "$STOCK_TMP"; exit 1; }
   ```
   - If the VM cannot reach a `pkg` repository, take the stock `/etc/rc.initial` from an image/archive of **exactly the same pfSense version** as shown in `/etc/version` (`cat /etc/version`). **Never** copy `/etc/rc.initial` from another pfSense version.
3. Install the `pfcontext` package (section 2): the new `/etc/cron.d/context`, `/etc/devd/context.conf`, `/usr/local/etc/newsyslog.conf.d/pfcontext.conf` and `/usr/local/etc/rc.d/pfcontext.sh` replace the outdated files. When run from `pkg`, the `devd` restart is deferred until the next `queue-runner.sh` run from `cron`; the hook refreshes `cron` (on pfSense do not send `SIGHUP` to `devd`).
4. On an already initialized VM make sure `/etc/context.d/firstboot` exists (`touch /etc/context.d/firstboot`), so that the next reboot is not treated as first initialization.

---

## 5. Diagnostics, unified log format and rotation (`newsyslog`)

If `ResizeZfs` sees GPT `[MODIFIED]`, it runs neither `gpart commit` nor `gpart undo`: an unfinished transaction may contain someone else's changes, and expansion does not continue until it is reviewed manually. On pfSense CE 2.9.2 (28–29 November 2026), during online disk growth the kernel reported that the table had been resized automatically, but `ResizeZfs` saw `modified=false` and performed the expansion. The scenario with a visible `[MODIFIED]` on a target system is `NOT_TESTED`.

If a `resize.failed.*` entry remains with an unfinished GPT or file system change phase, new expansion events are kept and not executed until an administrator reviews it. Before resuming, establish the actual state of the named device and the cause of the error; do not delete the marker merely to retry.

If, while an interface address is being changed, the default route changes without a confirmed owner or the routing table cannot be read, the log names the path of the saved network snapshot. Such a route is not restored automatically: check the current network configuration and route manually. This limitation also applies when the route is removed as a side effect of a regular WAN change; the native scenario is `NOT_TESTED`.

### Unified `/var/log/context.log` record format
All components (`rc.d/pfcontext.sh`, `ContextOnly`, `ResizeZfs`, `queue-runner.sh`, `pfctl_off`, `net-state.sh`, `pfctl.sh`, `sync-conf.sh`, `reload-iface.sh`, `addsshkey.sh`) log through the shared `pfctx_log` function in `modules/lock.sh`, which automatically filters multi-line input and masks confidential data (passwords, bcrypt hashes, private and public SSH keys):

```text
YYYY-MM-DD HH:MM:SS [LEVEL] [pfcontext:VERSION] [PID:...] [RUN:RUN_ID] [SRC:EVENT_SOURCE] [MODULE] [RES:RESULT] [RC:CODE] message
```

- `LEVEL`: `INFO` | `WARN` | `ERROR` | `DEBUG` (`DEBUG` is enabled only with `PFCTX_LOG_DEBUG=1`).
- `SRC`: trigger source (`boot`, `cdrom`, `ifattach`, `ifdetach`, `devd_geom`, `cron`, `queue_runner`, `rc.d`, `net_change`, `deferred`, `manual`).
- `RES`: `OK`, `CHANGED`, `UNCHANGED`, `SKIPPED`, `ERROR`, `PARTIAL`, `RECOVERED`, `DEFERRED`.

### Native rotation with `newsyslog`
The package installs the template `/usr/local/etc/newsyslog.conf.d/pfcontext.conf`; the `pkg-post-install` hook and the boot service `/usr/local/etc/rc.d/pfcontext.sh` synchronize it to `/var/etc/newsyslog.conf.d/pfcontext.conf` (on pfSense CE 2.8.x and CE 2.9.x `system_log_rotation_setup()` generates `/etc/newsyslog.conf` with `<include> /var/etc/newsyslog.conf.d/*`, including installations with `/var` on a RAM disk):
```text
/var/log/context.log   root:wheel     640   7      1024  *     JBCN
```
- `640` (`root:wheel`) keeps unprivileged users from reading the log;
- `count=7`, `size=1024` KiB (1 MiB), `J` — compress archives (`bzip2` in `legacy` mode on CE 2.8.x and CE 2.9.x), `B` — no unstructured `logfile turned over` line inside `/var/log/context.log`, `C` — create the file on `newsyslog -C`, `N` — do not signal `syslogd`.

### Diagnostic commands on pfSense
```sh
pkg info -l pfcontext
/usr/local/etc/rc.d/pfcontext.sh status
tail -n 100 /var/log/context.log
newsyslog -n -v -f /var/etc/newsyslog.conf.d/pfcontext.conf
newsyslog -n -v /var/log/context.log
ls -la /var/run/pfcontext.* /var/run/pfcontext.events/ /etc/context.d/firstboot
pgrep -lf devd && pgrep -lf cron
PFCTX_LOG_DEBUG=1 /etc/context.d/ContextOnly
```
