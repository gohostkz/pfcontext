# pfcontext 0.4.29 (pre-release)

## Behaviour change
- **A `context.sh` without `PFCTL` no longer disables the firewall.** Previously a missing variable meant `PFCTL=NO`. Now the state of `pf` is not changed; `NO`/`0` disables it, `YES`/`1` enables it.

## Fixes since 0.4.27
- All keys of a multi-line `SSH_PUBLIC_KEY` are added to `config.xml` and `authorized_keys`; previously only the first one was taken into account while success was reported (0.4.28).
- `devd` restarted after a package upgrade no longer inherits the run identifier (0.4.28).
- Comments and documentation of `BLOCK_PRIVATE_NETWORKS`/`BLOCK_BOGON_NETWORKS` corrected: `YES` enables blocking (behaviour unchanged).

## Verification
- pfSense CE 2.9.2: SSH keys, password change, online ZFS expansion and configuration persistence after a hard reset were verified on a real VM with 0.4.28. The 0.4.29 change itself is verified by automated tests only.
- Not verified: DNS change, clean installation, recovery after interrupting a running operation.
- pfSense CE 2.8.x: the package is built but has not been tested on a real system.

## Known limitations
- When upgrading from old experimental builds, one form of the legacy `@reboot` job in `/etc/cron.d/context.pkgsave` is not recognized.
- During boot, contextualization may reconfigure interfaces and restart services before pfSense has finished booting.

## Release files
`pfcontext-0.4.29-freebsd16.pkg` (CE 2.9.x), `pfcontext-0.4.29-freebsd15.pkg` (CE 2.8.x), `SHA256SUMS`. Full history: `pfSense/CHANGELOG.md`.
