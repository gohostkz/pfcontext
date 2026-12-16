# pfcontext — installation and golden image

Native FreeBSD `pkg(8)` package for OpenNebula contextualization on pfSense. Context variables: [CONTEXT.md](CONTEXT.md).

## 1. Target

pfSense CE 2.9.x (`FreeBSD:16:amd64`). Boot runs once via `/usr/local/etc/rc.d/pfcontext.sh`; `/etc/rc.initial` is not used.

## 2. Install, upgrade, remove, rollback

Ready packages are in [`packages/`](../packages/) and in the GitHub release assets. `xmlstarlet` must be installed. Take a VM snapshot before an upgrade.

```sh
pkg install -y xmlstarlet
VERSION=0.8.1   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

| Action | Command on pfSense (`root`) |
| --- | --- |
| Install | `pkg add` of the release package (above) |
| Upgrade, reinstall (restores the 24 files) | `env PKG_UPGRADE=true pkg add -f "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"` |
| Remove | `pkg delete -y pfcontext` |
| Rollback (same ABI) | `env PKG_UPGRADE=true pkg add -f "$OLD_PKG"` |

`OLD_PKG` is the path or URL of the older `pfcontext-<version>-freebsd16.pkg`.

Keep `PKG_UPGRADE=true` in these two commands: they are right for any package version. `pkg add -f` runs the scripts of the package being installed, and `pkg(8)` sets `PKG_UPGRADE` only for `pkg upgrade` and `pkg install -f`.

- Packages 0.5.09 and older treat every `pkg add`/`pkg add -f` without the variable as a new installation: the next boot replaces the SSH host keys and a `GUI default` web GUI certificate, and a VM without `dhcp.cleanup.done` can also get the first-installation DHCP cleanup. With them the variable is required.
- Packages newer than 0.5.09 ask `pkg(8)` whether pfcontext is already registered, so they replace nothing even without the variable, also on `pkg add` of a newer package without `-f`; an installation whose kind they cannot confirm plans nothing, with a notice.
- Do not set the variable for the first installation: only a confirmed new installation remembers the certificate and SSH host keys for the clones of an image. `pkg delete` followed by `pkg add` is a new installation.

After an install, upgrade or rollback: `pkg info pfcontext && cat /etc/context.d/VERSION`.

## 3. Golden image (VM template)

Two steps on the template VM, as `root`. Do **not** reboot the template between them or afterwards: the first boot replaces the web GUI certificate and the SSH host keys, and all clones would share the new ones. If it was booted, repeat both steps.

Start from a freshly installed pfSense without bridges `BRIDGEn` (see the limitation in [ROADMAP.md](ROADMAP.md#6-known-limitations)).

**1. Install the package.** Reinstall if the template was rebooted after an earlier installation (an upgrade records neither the certificate nor the SSH host keys):

```sh
pkg delete -y pfcontext     # skip if not installed
pkg install -y xmlstarlet
VERSION=0.8.1   # the version to install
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
2. Removes the own bridges `BRIDGEn` of pfcontext (the bridge, its interface role, its record line and the bridge filtering tunables that pfcontext wrote; the member roles and tunables of the administrator stay; [CONTEXT.md](CONTEXT.md#36-bridges-bridgen)), then removes the own IP Alias VIPs of pfcontext (foreign VIPs and own VIPs still referenced in `config.xml` refuse before any change; [CONTEXT.md](CONTEXT.md#37-interface-aliases-ethx_aliasy_)), then replaces the `admin` password with an unstored random one (unless `--keep-admin-password`).
3. One atomic `config.xml` commit: clears the `admin` SSH keys, anonymizes `revision/username` and `revision/description`, resets a disabled SNMP community to `public`, and removes what a clone gets from the context: on physical WAN/LAN/OPT roles the IPv4/IPv6 addresses, gateways (also `dhcp`/`dhcp6`) and `spoofmac`, all `gateways/gateway_item`, `defaultgw4/6`, `staticroutes/route` and `system/dnsserver`. The roles keep `if`, `descr` and `enable` (pfSense treats them as "None").
4. Removes `/root/.ssh/authorized_keys`, the pfcontext one-time state (`firstboot`, `net.pid`, the apply and DNS pending markers, the event queue, the saved log level `/etc/context.d/loglevel`), the cached addresses of physical roles (`/var/db/<if>_ip`, `_cacheip`, `_ipv6`, `_cacheipv6`; virtual interfaces and unrelated files stay) and `/cf/conf/rules.debug.old` (regular files only; symlinks are skipped with a warning), the root shell history and the pkg cache.
5. Writes `/etc/context.d/golden-image.manifest` (`0600`: version, date, SHA-256 of the certificate and SSH public keys, `admin_password_reset`).
6. Deletes the configuration backups (with `--clean-backups`), then empties the logs.
7. Releases the locks and runs `shutdown -p now`.

### Refusals and warnings

- **Refused before any change:** a rebooted template (`/var/run/pfcontext.cert.hold` missing), missing or mismatched installation records of the certificate or SSH host keys (also an invalid admin `bcrypt-hash` with `--keep-admin-password`), a non-`GUI default` certificate, a user other than `admin`, a CA, CRL or extra certificate, enabled SNMP, secret-like elements (VPN keys, pre-shared keys, bind passwords, tokens; only their XML paths are listed, nothing is removed), PPP interfaces, `gateway_group`, a firewall rule with a gateway, foreign virtual IPs, own IP Alias VIPs still referenced in `config.xml`, a VIP list that cannot be read, an enabled DHCP server, an enabled DHCPv6 server or Router Advertisements. Turn DHCP, DHCPv6 and Router Advertisements off on the template before `--all` if they are still enabled (keep console access).
- **Refused in step 2, nothing changed** (`--check` reports it too): `config.xml` references an own bridge `BRIDGEn` or its interface (rules, NAT, VLAN parent, groups, another bridge), LAN or WAN sits on a bridge device, or `config.xml` changes during the step. A bridge with the label but without a matching record is not removed (warning); one with an unconfirmed record stops the run until pfcontext has run once.
- **Warned only:** NAT rules, aliases, static maps, host overrides and VLAN/bridge/LAGG entries that can hold addresses; configuration backups left in `/cf/conf/backup/`.
- **Refused before the first change** (`--check` reports it too): `/var/log`, `/var/log/nginx` or the directory of `context.log` is a symlink; `context.log` has several hard links; `/cf/conf/backup` is a symlink or holds a symlink or a file with several hard links (also without `--clean-backups`).
- A failed log emptying, rotated-copy removal, `--clean-backups` removal or removal of a non-regular/undeletable `/etc/context.d/loglevel` stops the run with an error and the VM is **not** powered off (other failed removals in step 4 and a failed `pkg clean` only warn).

### Clone requirements

- The default password replacement means a clone needs `PASSWORD`, `PASSWORD_ROOT` or `SSH_PUBLIC_KEY` in the OpenNebula context; otherwise only a password reset at the console is left. `PASSWORD` and `PASSWORD_ROOT` are limited to 72 bytes: a longer value fails the normal (boot) run with `password_too_long`, leaves the random admin password and cleared SSH keys unchanged (the `SSH_PUBLIC_KEY` and `SSH_ENABLE` steps are skipped), and only the network written by the early step may already be in place; use a password of at most 72 bytes or reset the password at the console. The password is never stored. If a step after the replacement fails, run again with `--keep-admin-password` (and `--clean-backups` / `--no-poweroff` if they were used); if the earlier run already wrote `golden-image.manifest`, the repeat keeps `admin_password_reset=yes`; if step 3 or 5 failed before the manifest was written, the repeat records `admin_password_reset=no` although the password was replaced.
- `system/ssh/enable` is not changed: a clone inherits the SSH state of the template. With SSH off on the template a key alone gives no access, add `SSH_ENABLE="YES"` and a firewall rule. With SSH on, an inherited listener can start before the context is applied and stays on until `SSH_ENABLE="NO"` runs; `NO` is skipped after an earlier error in the same run. If the image must not start with SSH, turn it off on the template.
- Addresses of the physical WAN/LAN/OPT roles and the own IP Alias VIPs are not kept in the image (addresses of VLAN, bridge, LAGG and other virtual entries stay; check them; own VIPs are removed by `--all`, foreign VIPs refuse it): `ContextOnly --early` writes roles, addresses, the WAN gateway, DNS and interface aliases from the context into `config.xml` before pfSense configures the interfaces. Without a readable context CD-ROM the interfaces stay without an address until a context appears.

### Logs

- **Logs are emptied (truncated, not deleted) as the last step:** `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`. Rotated copies (`name.N`, `name.NN`, `name.NNN` with an optional `.bz2`, `.gz`, `.xz` or `.zst`) of all of them are deleted, also when the log itself is missing. Other names stay. Other logs and rotated copies that are symlinks or have several hard links (and a symlinked `context.log`) are skipped with a warning. `dmesg.boot` is not touched.

### Exit codes and checking a clone

| Code | Meaning |
| --- | --- |
| `0` | Ok (also the help). |
| `1` | A check or step failed, or a package transaction was found at the start or under the locks. After any failure after step 2 (`config.xml`, manifest, "cleanup incomplete", shutdown) the admin password is already replaced. |
| `2` | Invalid arguments. |
| `130` | Interrupted by SIGINT/SIGTERM during `--all`; locks and the temporary directory are released (after step 2 the admin password is already replaced). |
| `75` | A pfcontext run or a package transaction became active after the checks, or a lock is held. |

On a deployed VM, `pfcontext-golden-image --verify-clone` (read-only) compares the certificate of `config.xml` and the SSH host key files with the manifest (a key missing from the manifest or from disk is skipped), and checks the installation records, failed, retry and in-flight events in the queue, duplicated interface roles, whether `/var/run/pfcontext.cert.hold` is absent, and whether `firstboot` exists (a warning if not). It does not check the key the running `sshd` serves, addresses, routes or a clean application of the context. Compare `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` between clones.

What was checked on pfSense, by version: [ROADMAP.md](ROADMAP.md#5-verification-by-version); known limitations: [ROADMAP.md](ROADMAP.md#6-known-limitations).
