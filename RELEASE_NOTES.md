- The log of a refused network update now says what to do: for a `WAN_IF`/`LAN_IF` that selects a missing NIC, one NIC for both roles, or a role that would lose its NIC, it tells to remove the variable from the context or point it at an existing NIC (issue #6).
- The removal of a role (`lan` or `optN`) from `config.xml` is logged with the device, the address and the reason: `Removed vtnet1 → lan (10.1.1.1/24; role not in context plan)`. A role without a static address is logged as `no address`.

