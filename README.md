# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`/dev/cd0`, label `CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion, without modifying `/etc/rc.initial`.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.5.05/pfcontext-0.5.05-freebsd16.pkg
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
| [pfSense/CONTEXT.md](pfSense/CONTEXT.md) | Context variables: network, system, firewall, behaviour without variables, trust |
| [pfSense/INSTALL.md](pfSense/INSTALL.md) | Install, upgrade, rollback, golden image (VM template) |
| [RELEASE_NOTES.md](RELEASE_NOTES.md) | Current release: changes, what is verified, known limitations |
| [pfSense/CHANGELOG.md](pfSense/CHANGELOG.md) | History of releases |
| [pfSense/ROADMAP.md](pfSense/ROADMAP.md) | Open tasks and verification plan |
| [pfSense/tests/README.md](pfSense/tests/README.md) | Test suites |
| [packages/](packages/) · [SHA256SUMS](packages/SHA256SUMS) | Built packages and checksums |

## Status

0.5.05 is checked by automated tests only (533 passed); it has not been run on pfSense. What was checked on pfSense CE 2.9.2, and what was not, is in [RELEASE_NOTES.md](RELEASE_NOTES.md#verification) and [pfSense/ROADMAP.md](pfSense/ROADMAP.md).

## Build and test

Build options: `./pfSense/build-package.sh --help`; tests: [pfSense/tests/README.md](pfSense/tests/README.md).

Build for CE 2.9.x with `--target ce29`. The default `--target all` also builds a legacy target; its removal is open in [pfSense/ROADMAP.md](pfSense/ROADMAP.md) (stage 1).

```sh
# Build the package and local repo for CE 2.9.x
(cd pfSense && ./build-package.sh --target ce29)

# Run the full isolated regression suite
(cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh)
```

## Contributors

- [OpenAI Codex](https://github.com/codex) — reviewed interface role selection and updated the network interface documentation.
