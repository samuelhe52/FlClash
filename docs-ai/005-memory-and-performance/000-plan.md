# 005 — Memory limits and performance: Plan

| | |
| --- | --- |
| **Status** | Implemented ([action](001-action.md)) |
| **Anchor date** | 2026-12-29 |
| **Related** | [001](../001-ios-port/000-plan.md), [004](../004-tailnet-identity/000-plan.md) |

## Background

iOS limits the memory of a packet tunnel extension; Concord's documentation puts the limit at 50 MiB. Concord defends a lower budget by degrading and then dropping connections, and embedded Tailscale adds a Go runtime to the same process. The reference fork raised the budget and replaced the allocator. The maintainer asked for measurements before any such change.

Concord `75f4014f` on iOS, stock settings:

| Process footprint | Behavior |
| --- | --- |
| 32 MiB and above | Releases shared pools and stops recycling buffers |
| 38 MiB and above | Closes every connection, resets outbound sessions and clears DNS caches |
| 44 MiB | Configured budget |

## Alternatives & decisions

| Choice | Decided by | Reason |
| --- | --- | --- |
| Keep Concord's stock memory budget. | Maintainer | The heaviest measured workload peaked at 21.8 MiB. If a device needs more, `ConcordIosOptions` takes a budget and margin at start, so no Concord fork is required. |
| Keep Tailscale running whenever it is enabled and the VPN is on. Reaffirmed in [005](005-always-on.md). | Maintainer | Starting it on first use, as Mihomo does, would need Concord changes to routing and MagicDNS. It would save about 11 MiB and very little idle CPU. |
| Keep two Rust workers, Concord's iOS default. | Implementation | Four used 36% more CPU per reply than two in bursts, with lower throughput. One was slower in bursts. |
| Accept a core start about 22 ms slower than Mihomo's. | Maintainer | It happens once per start. The benchmark also includes durable profile writes that the extension's replay skips. |
| Don't ship the experimental Rust-to-Go packet handoff. See the later [shared queue](003-shared-tx.md). | Implementation | It cut wakeups by 67% for paced tailnet traffic but used 16% more CPU in continuous bursts. |

## How to measure

- **Don't call Mihomo Clash Mi.** Clash Mi's core isn't published for Simulator, so the Simulator comparison is Concord against Mihomo. Comparing the apps needs both on one iPhone, with the same profile and server.
- **Keep UI out of the process.** The watchdog counts the whole process. An early test host included SwiftUI and read 37–41 MiB with Tailscale on; the same Core without UI settled near 17 MiB.
- **Pass Go environment settings at launch.** Go copies the environment when its runtime starts. A relay setting made later was ignored, which looked like a 5–10 second Tailscale delay.

## Amendments

- 2026-12-29 · [Measure cold demand and sustained traffic](002-tailnet-lab.md)
- 2026-12-29 · [Shared outbound batches and selective wakes](003-shared-tx.md)
- 2026-12-29 · [Start eligible iOS nodes on demand](004-on-demand.md)
- 2026-12-29 · [Keep Tailscale running with the VPN](005-always-on.md)
- 2026-12-29 · [iPhone baseline before the shared transmit queue](006-iphone-baseline.md)
- 2026-12-29 · [TCP keep-alive defaults and idle traffic](007-tcp-keep-alive.md)
