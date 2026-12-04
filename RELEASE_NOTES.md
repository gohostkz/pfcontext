# pfcontext 0.5.03 (pre-release)

## Behaviour changes since 0.4.29
- **`WAN_IF`/`LAN_IF` are strict and a wrong one is ignored (0.5.03).** Only `ETH0`–`ETH50` in upper case, without blanks or quotes, is valid. A wrong variable (format, missing or bad `ETHx_MAC`, MAC declared twice) is logged as ignored with its reason code (for example `invalid_wan_if`) and the other, correct variable is applied; the ignored role follows `TYPE` or `config.xml`. A conflict where the valid variable takes the NIC of the other role is refused whole.
- **The network from the context is written to `config.xml` before pfSense starts (0.5.02).** `ContextOnly --early` runs in `/etc/rc.custom_boot_early` after `iface-remap.sh`: roles, addresses, the WAN gateway, DNS servers and the host name go into `config.xml` only, so pfSense configures the interfaces from them and the first console menu shows the context addresses. Nothing live is changed there; password, SSH and the rest stay with the boot service, which finds the network unchanged. Without the CD-ROM or with an invalid network context the early step changes nothing. The package adds a second marked line to `/etc/rc.custom_boot_early` (also on upgrade) and `pkg delete` removes both.
- **`pfcontext-golden-image --all` removes addresses and routes (0.5.02).** On physical WAN/LAN/OPT roles it removes IPv4/IPv6 addresses, gateways (including `dhcp`/`dhcp6`) and `spoofmac`, and it removes all gateways, `defaultgw4/6`, static routes and DNS servers; the roles keep `if`, `descr` and `enable`. PPP interfaces, gateway groups, a firewall rule with a gateway, virtual IPs and an enabled DHCP server make it refuse the run; NAT rules, aliases, static maps, host overrides and virtual interface entries only produce a warning. Older addresses stay in `/cf/conf/backup/`.
- **NICs are matched to `ETHx_MAC` by the permanent address (0.4.45).** `hwaddr` is used when pfSense shows one (an applied `spoofmac`), otherwise the current address. An active address that differs from the context MAC is set to it. A clone that kept the image MAC addresses is therefore found by its real MAC; this is verified only by automated tests.
- **Disk expansion recovery is simpler (0.4.43–0.4.44).** `zpool online -e` runs on every `ResizeZfs` pass, also on a full pool. An earlier failure no longer blocks new events, and a new event runs at once even if a retry is scheduled. An event arriving during a run is handled by the queue service within a minute. If a run is interrupted after the partition grew, the repeat waits briefly and runs `zpool online -e` once more. If the pool then still lags far behind the partition (by more than 1 GiB and 1/32 of the partition), the run fails transiently and the queue retries it, checking again on every attempt; a pool that is simply full is reported as unchanged. A repeat does not start by itself after a clean "unchanged" result: it needs a boot, a GEOM size change or a manual run.
- **Automatic OPT roles are bound to the NIC MAC address.** A new NIC takes the lowest free number, including one freed by a removed NIC, and OPT numbers can differ from earlier versions.
- **Two early boot lines (0.5.02).** The package adds `iface-remap.sh` and `ContextOnly --early` to `/etc/rc.custom_boot_early` (also on upgrade); `pkg delete` removes only these two lines.
- **An assignment can be removed at boot.** This happens to an `optN` with the default `OPTn` description whose MAC is neither on a NIC nor in the context. Firewall rules, bridge members and other references to it are not cleaned up. A copy of `config.xml` is kept in `/cf/conf/backup/`.
- A `config.xml` with a duplicated interface role now rejects the update before any change.
- Only `wan`, `lan` and `opt1`–`opt9999` are recognized as `TYPE`; other values log a warning and get a free OPT role.

## New since 0.4.29
- `pfcontext-golden-image` prepares a template VM (0.5.01): with no arguments it prints the help; `--check` reports readiness, `--all` replaces the `admin` password with an unstored random one (`--keep-admin-password` keeps it), clears admin SSH keys, anonymizes the config revision, removes pfcontext one-time state, the context log, root history and the pkg cache, writes a manifest and powers the VM off; `--verify-clone` checks a deployed VM. A template that was rebooted after the installation, or that holds secret-like data in `config.xml`, is refused before any change. Clones need `PASSWORD`, `PASSWORD_ROOT` or `SSH_PUBLIC_KEY` in the context (`PASSWORD_BASE64` and `CRYPTED_PASSWORD*` are ignored); the script leaves `system/ssh/enable` as in the template, so with SSH off a key also needs `SSH_ENABLE="YES"`. Details: `pfSense/INSTALL.md`, "Golden image".
- `WAN_IF` and `LAN_IF` context variables (`ETH0`–`ETH50`) choose the NIC of the `wan` and `lan` roles by `ETHx_MAC`; without them `TYPE` works as before, there is no default (0.4.45). The values are checked before any change. Details, migration and a limit are in the README.
- SSH host keys present at installation are replaced after the next boot (0.4.41).
- The web GUI certificate present at installation is replaced after the next boot (0.4.40).
- `SSH_ENABLE` context variable (0.4.38).
- A fresh installation once removes the installer default LAN DHCP and DHCPv6 settings, including router advertisements (0.4.38–0.4.39).

## Fixes since 0.4.29
- Event-triggered runs no longer reconfigure the network while pfSense boots; they are queued and applied by the boot service. Reconfiguring during boot could move the LAN route to another interface and cut access. A warning is logged for overlapping subnets (0.4.37).
- Removing a NIC no longer shifts the following OPT roles and their settings (0.4.34).
- After a NIC is removed or renamed by the OS, the boot no longer stops at the interface assignment prompt in the verified cases (0.4.35–0.4.36).
- Saving an interface no longer rewrites unrelated settings in `config.xml` (0.4.30).
- An explicitly requested `TYPE=optN` is no longer taken by a NIC without `TYPE` (0.4.31).
- Assignments on virtual interfaces that share a MAC with a context NIC are no longer removed (0.4.32).
- An existing role such as `opt08` no longer breaks OPT numbering; the early error log shows the real version (0.4.33).

## Verification
- Automated tests on 0.5.03: 530 passed, 0 failed, 0 skipped. The role conflicts are verified only by automated tests.
- On pfSense CE 2.9.2 with 0.5.03 (one clone, snapshot and console): with valid `WAN_IF`/`LAN_IF` nothing changed; a swap of the roles by `ETHx_MAC` after the NIC order changed worked (early step `xml=SAVED`, boot run exit 0, default route through the new WAN NIC, `iface-remap.sh` left `config.xml` unchanged with a warning); `WAN_IF='eth2'` with a valid `LAN_IF` was ignored (`ignored (invalid_wan_if)` in the early step and in the boot run), the roles and addresses stayed, exit 0. Not checked on pfSense: the role conflicts (`ignored_<role>_if_conflict`, `role_nic_conflict`) need a third NIC, a missing `ETHx_MAC`, a wrong `LAN_IF`.
- pfSense CE 2.9.2 with 0.5.02 (one template, two clones, snapshot and console): the template was prepared with `pfcontext-golden-image --all`; a clone with `WAN_IF=ETH2`/`LAN_IF=ETH1` got its roles by `ETHx_MAC` although the image had them swapped, the early step wrote `config.xml`, the boot run found the network unchanged, the console showed the context addresses without Enter, the default route went through the WAN NIC and no `dhclient` ran. `WAN_IF=ETH0` without `ETH0_MAC` was refused safely. Not checked: a clone without the CD-ROM, a second reboot, a DHCP segment, a legacy image with addresses.
- Automated tests on 0.5.01: 517 passed, 0 failed, 0 skipped. `pfcontext-golden-image` is verified only by automated tests, not on pfSense.
- Automated tests on 0.4.45: 495 passed, 0 failed, 0 skipped. The matching by permanent MAC is not verified on pfSense.
- pfSense CE 2.9.2 with 0.4.45 (one VM, snapshot taken): `WAN_IF`/`LAN_IF` equal to the existing roles caused no change and no errors; `WAN_IF='ETH51'` and `LAN_IF='ETH4'` without `ETH4_MAC` were rejected before any change (permanent error), the WAN, LAN, route and `pf` stayed as they were, and the next run after the corrected context was clean. Not verified on pfSense: moving or swapping a role, Realtek ↔ VirtIO, a changed NIC order, `ETH0`/`ETH50` as values, a clone of an image.
- Automated tests on 0.4.44: 478 passed, 0 failed, 0 skipped. The new disk expansion behaviour is not verified on pfSense.
- Automated tests on 0.4.42: 477 passed, 0 failed, 0 skipped. `ResizeZfs` was restructured without an intended behaviour change; it is not verified on pfSense.
- Automated tests on 0.4.41: 477 passed, 0 failed, 0 skipped. The SSH host key replacement is not verified on pfSense.
- pfSense CE 2.9.2 with 0.4.40, clone of an image with new MAC addresses: the certificate was replaced; the SSH host keys came from the image; the context was not applied to the interfaces that kept the image MAC addresses.
- Automated tests on 0.4.40: 475 passed, 0 failed, 0 skipped.
- pfSense CE 2.9.2 with 0.4.40: upgrade (no certificate recorded, as expected). With an installation record created by hand, the certificate was kept while the current boot marker existed and replaced after it was removed, as a reboot does: new certificate and key served, old one deleted, web GUI reachable, SSH keys and admin password unchanged.
- pfSense CE 2.9.2 with 0.4.39: a fresh installation removed the installer default DHCP and DHCPv6 settings once; `SSH_ENABLE=YES` switched SSH on.
- pfSense CE 2.9.2 with 0.4.40: after a fresh installation, power-off and start the certificate was replaced within a minute of the boot service starting; new certificate served, old one deleted, web GUI reachable, no errors logged.
- pfSense CE 2.9.2 with 0.4.40: `SSH_ENABLE=NO` and then `YES` switched Secure Shell off and on (confirmed by the log).
- pfSense CE 2.9.2, across versions 0.4.33–0.4.37: package upgrades, repeated runs without changes, NIC hot add and removal, filling a freed OPT number, reboot, device renaming at boot (including Realtek to VirtIO), boot after removing or replacing a NIC while powered off, and replacing a NIC with one in the LAN subnet without losing LAN access.
- SSH keys, password change, online ZFS expansion and configuration persistence after a hard reset were last verified separately with 0.4.28.
- A new CE 2.9.2 VM with 0.4.37: installation from `packages/`, first contextualization and reboot, including GPT repair and disk expansion.
- Not verified: changing DNS on a configured VM, recovery after interrupting a running operation.
- Covered by automated tests only: `TYPE` validation, shared-MAC virtual interfaces, duplicated roles.
- pfSense CE 2.8.x is no longer supported; no package is published for it.

## Known limitations
- OpenNebula context variables that pfcontext does not read are ignored without a warning, for example `ETHx_METHOD`, `ETHx_IP6*`, `DNS`, `START_SCRIPT`, `FILES_DS`, `REPORT_READY`, `PASSWORD_BASE64` and `GROW_ROOTFS="NO"` (it does not stop the disk expansion). The list is in the README, section "OpenNebula variables that are not supported".
- A different `PASSWORD` from the context can be written by the boot service even when a network step was refused (for example by `ignored_<role>_if_conflict` or `role_nic_conflict`); the password is never rolled back.
- A wrong `WAN_IF`/`LAN_IF` is ignored and the role follows `TYPE` or `config.xml`; on an image the roles keep their `<if>`, so a NIC still gets its address from `ETHx_IP`.
- Not covered in the early step: several inherited gateways with an automatic default gateway; the delivery of a signal during the mount has no test.
- **A live change of the WAN subnet can fail the first run (since 0.4.29; reproduced on pfSense CE 2.9.2 with 0.5.01).** If a running VM gets a context with an address in another subnet than its static WAN (or a context arrives after the early boot step), the old default route disappears while the address is replaced; the run treats this as an error, refuses the network change (it undoes its own live steps) and the queue repeats it after about two minutes, with no LAN address and no default route meanwhile. The early boot step and an image without addresses avoid this on a cold boot; the live path still has the defect (ROADMAP).
- If a VM is deployed from a saved image and gets other MAC addresses, the context is not applied to the interfaces that keep the image MAC addresses, without a warning; the clone then uses the addresses of the image (reproduced on pfSense CE 2.9.2 with 0.4.40). 0.4.45 matches by the permanent MAC (`hwaddr`) and sets the active address to the context MAC; this is verified only by automated tests, not on pfSense.
- Two interfaces in overlapping subnets are an invalid design: routing is ambiguous and access can be lost.
- A NIC added while the VM was off is configured at the end of the boot.
- A LAN or OPT NIC added to a running VM may stay unreachable until a reboot (reported once, not reproduced). A new OPT interface has no firewall rules, as usual in pfSense.
- Before taking a VM image: install the package, run `pfcontext-golden-image --all` (or power off without a reboot), otherwise clones share the renewed certificate and SSH host keys. An upgrade records neither.
- The console assignment prompt can still appear if WAN or LAN lost its NIC, the context cannot be read, a removed NIC's assignment has a custom description, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.
- It is not tested whether `/etc/rc.custom_boot_early` survives a pfSense upgrade.
- When upgrading from old experimental builds, one form of the legacy `@reboot` job in `/etc/cron.d/context.pkgsave` is not recognized.

## Files
In [`packages/`](packages/): `pfcontext-0.5.03-freebsd16.pkg` (CE 2.9.x), `SHA256SUMS`. Full history: `pfSense/CHANGELOG.md`.
