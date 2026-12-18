# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`/dev/cd0`, label `CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT, bridges, IP aliases), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion, without modifying `/etc/rc.initial`.

## Installation

On pfSense CE 2.9.x, as `root` (upgrade, rollback and removal: [pfSense/INSTALL.md](pfSense/INSTALL.md#2-install-upgrade-remove-rollback)):

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.8.5/pfcontext-0.8.5-freebsd16.pkg
```

Contextualization runs at the next boot; to run it now: `/etc/context.d/ContextOnly`.

## Quick start

OpenNebula VM template (`NETWORK="YES"` makes OpenNebula generate the `ETHx_*` values; the interface roles are added by hand):

```text
CONTEXT = [
  NETWORK        = "YES",
  WAN_IF         = "ETH0",
  LAN_IF         = "ETH1",
  SET_HOSTNAME   = "fw01",
  SSH_PUBLIC_KEY = "$USER[SSH_PUBLIC_KEY]",
  PASSWORD       = "change-me" ]
```

All variables and their values: [pfSense/CONTEXT.md](pfSense/CONTEXT.md).

## Documentation

| Document | Contents |
| --- | --- |
| [pfSense/CONTEXT.md](pfSense/CONTEXT.md) | Context variables, rules, passwords, automatic operations, trust |
| [pfSense/INSTALL.md](pfSense/INSTALL.md) | Install, upgrade, rollback, golden image (VM template) |
| [RELEASE_NOTES.md](RELEASE_NOTES.md) | Changes of the current release |
| [pfSense/CHANGELOG.md](pfSense/CHANGELOG.md) | History of releases |
| [pfSense/ROADMAP.md](pfSense/ROADMAP.md) | Open tasks and known limitations |
| [pfSense/VERIFICATION.md](pfSense/VERIFICATION.md) | What was checked on pfSense, by version |
| [pfSense/tests/README.md](pfSense/tests/README.md) | Test suites |
| [packages/](packages/) · [SHA256SUMS](packages/SHA256SUMS) | Built packages and checksums |
