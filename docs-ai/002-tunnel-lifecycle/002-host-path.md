# 002.002 — When a host path update invalidates the dashboard

**Context.** In upstream FlClash `3bd22c49`, a connectivity callback with an unchanged VPN flag advances the host epoch. `RoutedProbe` immediately drops the displayed IP and service results and bypasses the usual throttle. Upstream relies on each platform to report only real changes: Android's `NetworkReports` drops a repeated path and the desktop watcher settles a burst before reporting. Our original `CorePlugin` forwarded every `NWPathMonitor` callback, including ones with no change to the route. The fault was in the port, not in upstream's rule.

**Decision.** The iOS host compares consecutive `NWPathMonitor` snapshots and tells Flutter only about a different one, as Android does. A snapshot holds reachability, the Wi-Fi and VPN flags, the active physical interface, the addresses of every physical interface, gateways, IP families and DNS. The flags alone cannot distinguish two networks on the same Wi-Fi interface. A time-based debounce could hide a quick disconnect and reconnect. The addresses include Wi-Fi's while cellular carries the traffic, because the LAN card shows them.

Shared Dart code stays as upstream has it. An earlier draft forwarded repeats with a flag and changed the epoch rule in `lib/application.dart`. That moved a platform concern into upstream code.

The app Core used to get a second chance at its resolvers from a repeated callback. `IosCore._pushDns` now makes one retry of its own when a push fails or finds no resolver. The [extension's physical network monitor](../003-dns-and-routes/000-plan.md#other-decisions) still decides when Concord drops connections.

**Physical iPhone, earlier build.** Before filtering, the app logged two pairs of callbacks one second apart with both flags unchanged. The old log cannot distinguish identical paths from real changes behind the same flags. A build that filtered in the host was then tested through a Wi-Fi disconnect and reconnect. It suppressed 10 equivalent updates and delivered 9 distinct snapshots, including both Wi-Fi transitions. The same packet tunnel process stayed alive. The dashboard showed an exit IP and all services available after the switch. That build compared only the active interface's addresses and had no resolver retry.

**Physical iPhone, merged build.** The maintainer tested a release build of `7ca19cb5` and confirmed that the dashboard behaves correctly. The test plan was to turn Wi-Fi off and on with the VPN running and see the IP update once and stay. No log was captured.

## Limits

- The original burst was intermittent and did not recur during the initial dashboard observation, so a short test cannot rule it out. The trace cannot attribute every refresh to duplicate callbacks. Core route changes can independently trigger a probe.
- A callback that changes the VPN flag does not advance the epoch, as upstream decided. FlClash's own VPN switches Cores, which refreshes the dashboard anyway. Another app's VPN can leave the previous exit IP on screen until the next route change or manual refresh.
- Networks with identical observed settings and no intervening loss of connectivity remain indistinguishable. The app does not request SSID access or track individual external tunnel interfaces.
- The time to the first successful DNS or HTTPS response remains unmeasured on a device.
