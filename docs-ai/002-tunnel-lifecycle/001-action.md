# 002 — Tunnel ownership and lifecycle: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | Packet tunnel that replays an accepted profile | `620eebf4` |
| 2026-12-29 | One VPN controller for the app and Control Center | `c6dd4ba7` |
| 2026-12-29 | Switching between Cores without replaying requests | `cc7128a8` |
| 2026-12-29 | Dashboard follows the system VPN session | `009e005a` |
| 2026-12-29 | Host reports a network path only when it changes; confirmed on the iPhone | `76880c4f` |

## Outcome & current state (as of 2026-12-29)

Implemented as planned. The native side is in `ios/PacketTunnel/` and `ios/Shared/TunnelController.swift`; the Flutter side is `lib/core/ios/backend.dart` and `lib/providers/actions/setup_ios.dart`.

## Evidence

- **Simulator.** Four real Core sessions across two processes passed, covering offline replay, authenticated IPC and DNS over an inherited descriptor. There was no system VPN.
- **Tests.** `test/core/ios/backend_test.dart` covers Stop preempting a waiting Start and lost connections retiring their requests. `test/providers/ios_auto_run_test.dart` covers adopting a VPN started outside the app. `test/ios/TunnelTests.swift` covers plan mismatches and exclusive ownership.
- **Physical iPhone.** The VPN started from the app and kept running for more than nine minutes. The [host path check](002-host-path.md) later confirmed that the app saw Wi-Fi disconnect and reconnect without replacing the tunnel process. Sleep and the DNS and HTTPS recovery deadline remain unverified.

## Open issues

- The app starts the extension before it idles its own Core, so both hold the same configuration for a moment. They must avoid binding the same fixed port. The [DNS decision](../003-dns-and-routes/000-plan.md#the-dns-listener) covers this overlap.
