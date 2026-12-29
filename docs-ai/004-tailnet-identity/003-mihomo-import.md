# 004.003 — Mihomo Tailscale import is a conversion

The maintainer chose to document the [supported profile forms](../../README.md#ios-profiles) rather than broaden the importer. Stock Concord `75f4014f` already [quarantined `type: tailscale`](https://github.com/concord-net/concord/blob/75f4014f/crates/config/src/profile.rs#L1539-L1555). The rest of a profile could load with a warning, but the node could not carry traffic. Concord uses `mesh.tailscale` for a network the device joins, not a named proxy that a group can select.

The iOS importer is stricter about accepting the whole profile. It removes the node and recognizes only the three `dailyTailnetRules` forms targeting it. A remaining reference, such as a custom domain rule or group membership, fails the import. Dropping the reference could send traffic elsewhere, and signing in through the app does not recreate that routing. This is a difference in profile acceptance, not a loss of working Mihomo proxy support.

`_readNode` accepts `name`, `type`, `hostname`, `control-url`, `auth-key`, `state-dir`, `ephemeral`, `udp` and `accept-routes` only. It rejects `ephemeral: true` and `udp: false`. The app owns the state directory, strips any profile `mesh` section and asks before applying the device settings. The [login and consent rules](000-plan.md#alternatives--decisions) also apply to imports.
