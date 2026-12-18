Changes since 0.7.1 (the previous full release; 0.8.0–0.8.4 were published as pre-releases).

**Interface aliases**
- New `ETHx_ALIASy_*` (IPv4 and IPv6, global or ULA) write pfSense IP Alias virtual IPs into `config.xml`. A change on a running VM is applied to the interface at once, without a reboot: added addresses are configured, removed or changed ones are taken down. Only aliases of pfcontext are touched; the main address, other virtual IPs and the default route stay (issue #8).
- The packet filter is reloaded after such a change only while pf is enabled.
- An interrupted or failed change is finished by a later run. On an interface with a dynamic main address the first live IPv4 address is not taken down; a warning says that it goes away after a reboot or an interface reload.
- An `optN` with a pfcontext alias and no `ETHx_TYPE` gets address changes again.

**Clones and the golden image**
- A clone with another NIC model no longer stops at the interface prompt: a physical role whose device is absent moves to the NIC chosen by `WAN_IF`, `LAN_IF` or `ETHx_TYPE` (issue #4).
- `lan` is removed with its own aliases when NIC and aliases are gone from VM and context; `wan` is never removed (issue #5).
- `pfcontext-golden-image --all` also deletes rotated `utx.lastlogin`, physical address caches in `/var/db` and `/cf/conf/rules.debug.old` (issue #7).
- With `PFCTL=NO`, the SSH host keys and the GUI certificate of a clone are replaced as well.

**Log**
- A refused `WAN_IF`/`LAN_IF` says what to do about it (issue #6).
- A role removed from `config.xml` is logged as `Removed vtnet1 → lan (10.1.1.1/24; role not in context plan)`; a change of the role number by `ETHx_TYPE` as `Renamed re0: opt6 → opt8 (192.168.201.15/24)`.

**Fixes and documentation**
- A short read of `context.sh` or a lost verified copy is unreadable and retried, not taken as an empty context.
- `PASSWORD` over 72 bytes is documented. With `PFCTL=YES` and a second interface, SSH and the WebGUI on WAN close at the next filter reload (pfSense adds its anti-lockout rule to WAN only with one interface).
- `CONTEXT.md` is a compact reference with one table of variables; the verification history is in `VERIFICATION.md`.
