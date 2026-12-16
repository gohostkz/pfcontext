# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`/dev/cd0`, label `CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion, without modifying `/etc/rc.initial`.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.8.1/pfcontext-0.8.1-freebsd16.pkg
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
| [RELEASE_NOTES.md](RELEASE_NOTES.md) | Changes of the current release |
| [pfSense/CHANGELOG.md](pfSense/CHANGELOG.md) | History of releases |
| [pfSense/ROADMAP.md](pfSense/ROADMAP.md) | Open tasks, what is verified on pfSense by version, known limitations |
| [pfSense/tests/README.md](pfSense/tests/README.md) | Test suites |
| [packages/](packages/) · [SHA256SUMS](packages/SHA256SUMS) | Built packages and checksums |

## Status

Current version of this branch: 0.8.2, not released yet and not checked on pfSense; the install command above uses the pre-release 0.8.1 (the last full release is 0.7.1). What was checked on pfSense CE 2.9.2 by version is in [pfSense/ROADMAP.md](pfSense/ROADMAP.md#5-verification-by-version); the known limitations are in [pfSense/ROADMAP.md](pfSense/ROADMAP.md#6-known-limitations).

## Build and test

Build options: `./pfSense/build-package.sh --help`; tests: [pfSense/tests/README.md](pfSense/tests/README.md).

Build for CE 2.9.x with `--target ce29`. It writes `<out-dir>/pfsense-2.9-freebsd16/pfcontext-<VERSION>.pkg` and `.pkg.sha256` (default `<out-dir>` is `pfSense/dist`). The default `--target all` builds the same target and also writes `<out-dir>/SHA256SUMS`. The prebuilt release asset in [`packages/`](packages/) is named `pfcontext-<VERSION>-freebsd16.pkg`; the build output keeps the name `pfcontext-<VERSION>.pkg`.

```sh
# Build the package and local repo for CE 2.9.x
(cd pfSense && ./build-package.sh --target ce29)

# Run the full isolated regression suite
(cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh)
```