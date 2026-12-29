# 002 — Tunnel ownership and lifecycle: Plan

| | |
| --- | --- |
| **Status** | Implemented ([action](001-action.md)) |
| **Anchor date** | 2026-12-29 |
| **Related** | [001](../001-ios-port/000-plan.md), [003](../003-dns-and-routes/000-plan.md) |

## Background

On iOS the VPN runs in a Network Extension, a separate process that outlives the app. iOS can suspend the app at any time, and the user can start or stop the VPN from Settings or Control Center while Flutter isn't running. The app therefore can't own the VPN the way it does on desktop.

## Design

There are two Concord instances. With the VPN off, the app uses one linked into its own process, for example to test proxies. With the VPN on, it talks to the extension's over a Unix socket in the App Group. `IosCore` switches between them and uses one at a time.

The app applies a profile, Concord saves it as accepted, and the app publishes a plan (`vpn.json`) naming that saved generation, its digest and the VPN options. The extension replays the accepted profile. It needs neither Flutter nor the network to start.

## Alternatives & decisions

| Choice | Decided by | Reason |
| --- | --- | --- |
| Start manually only. No On Demand rules, and any found on the saved configuration are cleared. | Maintainer, over an optional On Demand switch | If iOS stops the extension, the VPN stays off until the next manual start. This is not a kill switch. |
| Offer the switch in FlClash, Settings and Control Center (iOS 18 or later), all driving one saved configuration. | Maintainer | The app and the control share `TunnelController` and read the status from iOS, so neither keeps its own idea of whether the VPN runs. The VPN must be started once in the app first. |
| The latest request wins, and Stop reaches iOS even while a Start is waiting. | Implementation | `VPNRequests` drops superseded work by revision. `IosCore.stopTunnel` bypasses the Dart queue; queued behind a Start, it would have to wait for the connection it is meant to cancel. |
| Treat a VPN status callback as a hint to read the current state, never as a command. | Implementation | Callbacks can arrive late, and the change may have come from outside the app. |
| Refuse to start when the plan and the accepted profile name different generations, or when Concord fell back. | Implementation | Stock Concord returns no digest on replay. Without this check the VPN could run a profile other than the one shown. |
| Tie each request to one connection generation. | Implementation | A request meant for the app's Core must not reach the tunnel's after a switch. Requests on a lost connection fail; they are not replayed. |
| When the tunnel takes over, give the app's Core a fallback profile in a separate `idle` home. The extension does the same as it stops. | Implementation, following the reference fork | A configured Core holds its DNS port even when its engine is stopped. Applying the fallback in the real home would overwrite the accepted profile the extension replays. |
| Serve the app from our own Swift listener (`CoreListener`), not `concord_listen`. | Implementation | Concord's listener works once per process, and iOS can reuse the extension process for the next start. |
| Send the socket token only through the VPN provider message, new for each run. | Implementation | The socket gives full control of the Core. The listener also checks the peer's user ID. |
| Let one tunnel own the state, through a file lock held by the extension (`TunnelLease`). | Implementation | An old and a new run must not share the Tailscale identity or the accepted profile. |
| Keep the app's databases out of the App Group. | Implementation, following the reference fork | iOS kills an app that is suspended while it holds a file lock there. |
| Apply Tailscale and route-acceptance changes live. Offer a restart for the other VPN options. | Implementation | The user decides when to interrupt the connection. |
| Clean up a failed or stopped run in process, without Clash Mi's forced exit. | Implementation | The next start may reuse the process, so nothing can depend on it ending. |

## Validation and acceptance criteria

- Start, Stop, Start leaves one tunnel, and a final Stop stays off.
- The VPN survives closing the app, and the app rejoins the same session with the right elapsed time.
- A failed start leaves no active session, and the next start works.
- After a path change or 30 minutes locked, the first DNS and HTTPS replies arrive within 10 seconds.

## Amendments

- 2026-12-29 · [When a host path update invalidates the dashboard](002-host-path.md)
