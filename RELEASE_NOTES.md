# pfcontext 0.4.37 (pre-release)

## Behaviour changes since 0.4.29
- **Automatic OPT roles are bound to the NIC MAC address.** A new NIC takes the lowest free number, including one freed by a removed NIC, and OPT numbers can differ from earlier versions.
- **An early boot script changes `config.xml` before pfSense checks interfaces.** The package adds one line to `/etc/rc.custom_boot_early`; `pkg delete` removes only that line.
- **An assignment can be removed at boot.** This happens to an `optN` with the default `OPTn` description whose MAC is neither on a NIC nor in the context. Firewall rules, bridge members and other references to it are not cleaned up. A copy of `config.xml` is kept in `/cf/conf/backup/`.
- A `config.xml` with a duplicated interface role now rejects the update before any change.
- Only `wan`, `lan` and `opt1`–`opt9999` are recognized as `TYPE`; other values log a warning and get a free OPT role.

## Fixes since 0.4.29
- Event-triggered runs no longer reconfigure the network while pfSense boots; they are queued and applied by the boot service. Reconfiguring during boot could move the LAN route to another interface and cut access. A warning is logged for overlapping subnets (0.4.37).
- Removing a NIC no longer shifts the following OPT roles and their settings (0.4.34).
- After a NIC is removed or renamed by the OS, the boot no longer stops at the interface assignment prompt in the verified cases (0.4.35–0.4.36).
- Saving an interface no longer rewrites unrelated settings in `config.xml` (0.4.30).
- An explicitly requested `TYPE=optN` is no longer taken by a NIC without `TYPE` (0.4.31).
- Assignments on virtual interfaces that share a MAC with a context NIC are no longer removed (0.4.32).
- An existing role such as `opt08` no longer breaks OPT numbering; the early error log shows the real version (0.4.33).

## Verification
- Automated tests on 0.4.37: 470 passed, 0 failed, 0 skipped.
- pfSense CE 2.9.2, across versions 0.4.33–0.4.37: package upgrades, repeated runs without changes, NIC hot add and removal, filling a freed OPT number, reboot, device renaming at boot (including Realtek to VirtIO), boot after removing or replacing a NIC while powered off, and replacing a NIC with one in the LAN subnet without losing LAN access.
- SSH keys, password change, online ZFS expansion and configuration persistence after a hard reset were last verified separately with 0.4.28.
- Not verified: clean installation and the first boot of a new VM, DNS change, recovery after interrupting a running operation.
- Covered by automated tests only: `TYPE` validation, shared-MAC virtual interfaces, duplicated roles.
- pfSense CE 2.8.x: the package is built but has not been tested on a real system.

## Known limitations
- Two interfaces in overlapping subnets are an invalid design: routing is ambiguous and access can be lost.
- A NIC added while the VM was off is configured at the end of the boot.
- The console assignment prompt can still appear if WAN or LAN lost its NIC, the context cannot be read, a removed NIC's assignment has a custom description, or a VLAN, QinQ, LAGG or PPP entry uses an affected device.
- It is not tested whether `/etc/rc.custom_boot_early` survives a pfSense upgrade.
- When upgrading from old experimental builds, one form of the legacy `@reboot` job in `/etc/cron.d/context.pkgsave` is not recognized.

## Files
In [`packages/`](packages/): `pfcontext-0.4.37-freebsd16.pkg` (CE 2.9.x), `pfcontext-0.4.37-freebsd15.pkg` (CE 2.8.x), `SHA256SUMS`. Full history: `pfSense/CHANGELOG.md`.
