# pfcontext — installation and golden image

Native FreeBSD `pkg(8)` package for OpenNebula contextualization on pfSense. Context variables: [CONTEXT.md](CONTEXT.md).

## 1. Target

pfSense CE 2.9.x (`FreeBSD:16:amd64`). Boot runs once via `/usr/local/etc/rc.d/pfcontext.sh`; `/etc/rc.initial` is not used.

## 2. Install, upgrade, remove, rollback

Ready packages are in [../packages/](../packages/) and GitHub release assets. `xmlstarlet` must be installed. Take a VM snapshot before upgrade.

```sh
pkg install -y xmlstarlet
VERSION=0.8.5   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

| Action | Command on pfSense (`root`) |
| --- | --- |
| Install | `pkg add` of the release package (above) |
| Upgrade, reinstall (restores the package files) | `env PKG_UPGRADE=true pkg add -f "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"` |
| Remove | `pkg delete -y pfcontext` |
| Rollback (same ABI) | `env PKG_UPGRADE=true pkg add -f "$OLD_PKG"` |

`OLD_PKG` is the path or URL of the older `pfcontext-<version>-freebsd16.pkg`. `VERSION=0.8.5` is the current pre-release; update it with the package links when a full release is published. A rollback keeps files that only the newer package had (for example `/etc/phpshellsessions/pfctxVipApply` after a rollback to 0.7.1); they stay until the package is upgraded again or removed.

Keep `PKG_UPGRADE=true` in the upgrade/reinstall and rollback commands: `pkg add -f` runs the package scripts, while `pkg(8)` sets it only for `pkg upgrade`/`pkg install -f`; the commands work for any version.

- Packages 0.5.09 and older treat `pkg add`/`pkg add -f` without it as a new installation: next boot replaces SSH host keys and a `GUI default` certificate, and a VM without `dhcp.cleanup.done` can get DHCP cleanup; they require the variable.
- Packages newer than 0.5.09 ask `pkg(8)` if registered and replace nothing even without it, including `pkg add` of a newer package without `-f`; unconfirmed install plans nothing with a notice.
- Do not set the variable for the first installation: only a confirmed new install records the certificate and SSH host keys for clones and announces their replacement after the next boot; `pkg delete` then `pkg add` is a new install.

After install, upgrade or rollback: `pkg info pfcontext && cat /etc/context.d/VERSION`.

## 3. Golden image (VM template)

Two steps on the template as `root`. `--check` is read-only; `--all` is destructive and changes the admin password, `config.xml` and system state. Do **not** reboot the template between them or afterwards: the first boot replaces the GUI certificate and SSH host keys, and all clones would share the new ones. If it was booted, repeat both steps. Start from a freshly installed pfSense without bridges `BRIDGEn` (see [ROADMAP.md](ROADMAP.md#5-known-limitations)).

**1. Install the package.** Remove and install again if the template was rebooted after an earlier installation (an upgrade records neither the certificate nor SSH host keys; removing clears the old records):

```sh
pkg delete -y pfcontext     # skip if not installed
pkg install -y xmlstarlet
VERSION=0.8.5   # the version to install
pkg add "https://github.com/gohostkz/pfcontext/releases/download/v${VERSION}/pfcontext-${VERSION}-freebsd16.pkg"
```

**2. Prepare the image** (no arguments prints help):

```sh
pfcontext-golden-image --check    # read-only readiness report
pfcontext-golden-image --all      # full preparation, then power off
```

Take the image after power-off.

| Option (only with `--all`) | Effect |
| --- | --- |
| `--keep-admin-password` | Do not change the admin password. Clones without `PASSWORD` or `PASSWORD_ROOT` keep the template password. |
| `--clean-backups` | Also delete `/cf/conf/backup/config-*.xml`, `backup.cache` and `config.xml.*` copies. Without it backups stay in the image. |
| `--no-poweroff` | Do not power off; run `shutdown -p now` yourself, without reboot. |
| `--dry-run` | Show the plan and warnings, change nothing. |
| `--yes` | Do not ask for confirmation (needed without a terminal). |

### What `--all` does, in this order

1. Summary, confirmation (`RESET`, or `YES` with `--keep-admin-password`), run/resize locks.
2. Removes own bridges `BRIDGEn` (bridge, interface role, record, filtering tunables; member roles/admin tunables stay; [CONTEXT.md](CONTEXT.md#36-bridges-bridgen)), then own IP Alias VIPs (foreign/referenced own VIPs refuse before any change; [CONTEXT.md](CONTEXT.md#37-interface-aliases-ethx_aliasy_)), then replaces `admin` password with unstored random unless `--keep-admin-password`.
3. One atomic `config.xml` commit clears admin SSH keys, anonymizes revision fields, resets disabled SNMP community to `public`, removes physical WAN/LAN/OPT IPv4/IPv6 addresses (including `dhcp`/`dhcp6`), interface gateways, `spoofmac`, all `gateways/gateway_item`, `defaultgw4/6`, static routes and DNS. Roles keep `if`, `descr`, `enable` (pfSense treats them as "None").
4. Removes `/root/.ssh/authorized_keys`, one-time state (`firstboot`, `net.pid`, runtime pending markers (apply, DNS, alias), event queue, log level), physical role caches `/var/db/<if>_{ip,cacheip,ipv6,cacheipv6}` (virtual/unrelated stay), `/cf/conf/rules.debug.old` (regular files only; symlinks skipped), root history and pkg cache.
5. Writes `/etc/context.d/golden-image.manifest` (`0600`: version, date, SHA-256 of certificate and SSH public keys, `admin_password_reset`).
6. Deletes backups with `--clean-backups`, then empties logs.
7. Releases locks and runs `shutdown -p now`.

### Refusals and warnings

- **Refused before any change:** rebooted template (`/var/run/pfcontext.cert.hold` missing); missing/mismatched installation records of certificate or SSH host keys (also invalid admin `bcrypt-hash` with `--keep-admin-password`); non-`GUI default` certificate; user other than `admin`; CA, CRL or extra certificate; enabled SNMP; secret-like elements (VPN keys, pre-shared keys, bind passwords, tokens; only XML paths listed, nothing removed); PPP interfaces; `gateway_group`; firewall rule with a gateway; foreign virtual IPs; referenced own IP Alias VIPs; unreadable VIP list; enabled DHCP, DHCPv6 or Router Advertisements. Turn DHCP, DHCPv6 and Router Advertisements off on the template before `--all` if enabled (keep console access).
- **Refused in step 2, nothing changed** (`--check` too): `config.xml` references an own bridge `BRIDGEn` or its interface (rules, NAT, VLAN parent, groups, another bridge), LAN/WAN sits on a bridge device, or `config.xml` changes during the step. A labelled bridge without a matching record is not removed (warning); an unconfirmed record stops the run until pfcontext runs once.
- **Warned only:** NAT rules, aliases, static maps, host overrides, VLAN/bridge/LAGG entries that can hold addresses; backups left in `/cf/conf/backup/`.
- **Refused before first change** (`--check` too): a symlink at `/var/log`, `/var/log/nginx`, the directory of `context.log` or `/cf/conf/backup`; a symlink or hard-linked file directly in `/cf/conf/backup` (also without `--clean-backups`); `context.log` with several hard links.
- A failed log emptying, rotated-copy/backup removal or non-regular/undeletable `/etc/context.d/loglevel` stops with error and VM is **not** powered off; other failed step 4 removals and failed `pkg clean` only warn.

### Clone requirements

- Default password replacement means a clone needs `PASSWORD`, `PASSWORD_ROOT` or `SSH_PUBLIC_KEY`; otherwise only console reset remains. Passwords over 72 bytes fail normal boot with `password_too_long`, leave random admin password and cleared SSH keys unchanged, skip `SSH_PUBLIC_KEY`/`SSH_ENABLE`, and only early-step network may be in place; use at most 72 bytes or reset at console. Password is never stored. If a step after replacement fails, repeat with `--keep-admin-password` (and used `--clean-backups`/`--no-poweroff`); an existing manifest keeps `admin_password_reset=yes`, while a repeat after failure before the manifest records `no` although password was replaced.
- `system/ssh/enable` is unchanged; clone inherits template SSH state. With SSH off, a key alone gives no access; add `SSH_ENABLE="YES"` and a firewall rule. With SSH on, an inherited listener can start before context and stays until `SSH_ENABLE="NO"` runs; `NO` is skipped after earlier error. Turn SSH off on template if needed.
- Physical WAN/LAN/OPT addresses and own IP Alias VIPs are not kept (VLAN/bridge/LAGG/other virtual addresses stay; check them; `--all` removes own VIPs, foreign VIPs refuse): `ContextOnly --early` writes roles, addresses, WAN gateway, DNS and aliases from context before pfSense configures interfaces. Without readable context CD-ROM, interfaces have no address until context appears.
- A live WAN subnet change can fail the first run and leave no LAN address/default route for about two minutes; early step avoids this only on cold boot ([ROADMAP.md](ROADMAP.md#5-known-limitations)). Without `wan`, LAN gateway `LANGW` affects LAN default route; LAN subnet change can leave old links on config error or be refused on running VM. Without readable context, or with removed NIC/custom role description/VLAN/QinQ/LAGG/PPP reference, pfSense may stop at console interface assignment prompt; a template role for a missing NIC also remains in `config.xml`.

### Logs

- **Logs are emptied (truncated, not deleted) as the last step:** `/var/log/context.log`, every `/var/log/*.log`, `/var/log/nginx/*.log`, `userlog`, `utx.log` and `utx.lastlogin`. Rotated copies (`name.N`, `name.NN`, `name.NNN`, optional `.bz2`, `.gz`, `.xz`, `.zst`) of all of them are deleted, also when the log itself is missing; other names stay. Other logs and rotated copies that are symlinks or have several hard links (and a symlinked `context.log`) are skipped with a warning. `dmesg.boot` is not touched.

### Exit codes and checking a clone

| Code | Meaning |
| --- | --- |
| `0` | Ok (also help). |
| `1` | Check/step failed, or a package transaction active at start. After any failure after step 2 the admin password is already replaced unless `--keep-admin-password` was used. |
| `2` | Invalid arguments. |
| `130` | SIGINT/SIGTERM during `--all`; locks/temp dir released (after step 2 the password is already replaced unless `--keep-admin-password` was used). |
| `75` | A pfcontext run/package transaction became active after checks, or lock held. |

On a deployed VM, `pfcontext-golden-image --verify-clone` (read-only) compares the config certificate and SSH host key files with the manifest (keys missing from manifest/disk skipped) and checks that installation records are gone, no failed/retry/in-flight queue events or duplicated roles exist, `/var/run/pfcontext.cert.hold` is absent, and `firstboot` exists (warning if absent). It does not check the running `sshd` key, addresses, routes or clean context application. Compare `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` between clones.

What was checked on pfSense, by version: [VERIFICATION.md](VERIFICATION.md); known limitations: [ROADMAP.md](ROADMAP.md#5-known-limitations).
