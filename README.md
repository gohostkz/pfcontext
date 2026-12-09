# pfcontext

OpenNebula VM contextualization package for **pfSense CE 2.9.x (FreeBSD 16 amd64)**.

`pfcontext` reads `context.sh` from the OpenNebula virtual CD-ROM (`/dev/cd0`, label `CONTEXT`) and safely reconciles network interfaces (MAC-mapped WAN/LAN/OPT), static IPv4/mask/gateway, DNS resolvers, hostname, `admin` password, SSH public keys, `pf(4)` policy, and root ZFS/UFS GPT disk expansion, without modifying `/etc/rc.initial`.

## Installation

On pfSense CE 2.9.x, as `root`:

```sh
pkg install -y xmlstarlet
pkg add https://github.com/gohostkz/pfcontext/releases/download/v0.5.14/pfcontext-0.5.14-freebsd16.pkg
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

0.5.14 passes 633 automated tests. On one pfSense CE 2.9.2 VM with one NIC the package was installed over 0.5.04, then a reboot and manual runs left `config.xml`, the route and the address unchanged, and the `pfcontext-golden-image` suite passed there (31 passed, 1 skipped); the bridges (`BRIDGEn`) were **not created on pfSense** (no second NIC): only parts of the code were run there, see [pfSense/ROADMAP.md](pfSense/ROADMAP.md#5-verification-by-version). On pfSense CE 2.9.2 the released 0.5.12 package was upgraded from 0.5.04 on one VM without WAN and the LAN gateway was checked with manual runs that took the gateway from a temporary copy of the context, then a reboot with the already written `LANGW`; `PF_CONTEXT_LOG_LEVEL=OFF` was checked with 0.5.11; reinstall and a new installation were checked with 0.5.10; `PF_CONTEXT=NO`/`YES` was checked with builds of the 0.5.09 code, the first start of a clone from a template with 0.5.08. What was checked on pfSense CE 2.9.2, and what was not, is in [pfSense/ROADMAP.md](pfSense/ROADMAP.md#5-verification-by-version); the known limitations are in [pfSense/ROADMAP.md](pfSense/ROADMAP.md#6-known-limitations).

## Build and test

Build options: `./pfSense/build-package.sh --help`; tests: [pfSense/tests/README.md](pfSense/tests/README.md).

Build for CE 2.9.x with `--target ce29`. The default `--target all` builds the same target and also writes `SHA256SUMS`.

```sh
# Build the package and local repo for CE 2.9.x
(cd pfSense && ./build-package.sh --target ce29)

# Run the full isolated regression suite
(cd pfSense && FAIL_ON_SKIP=1 REQUIRE_REAL_XMLSTARLET=1 sh tests/run.sh)
```