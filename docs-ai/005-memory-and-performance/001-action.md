# 005 — Memory limits and performance: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | Engine and tailnet probes, signed-device experiment | `79fce8a6`, `b5c2f787`, `67d5918e` |
| 2026-12-29 | Relay setting passed at launch in the lab | `361261fb` |
| 2026-12-29 | Memory, watchdog and tailnet CPU investigations | No code change |

## Outcome & current state (as of 2026-12-29)

The app ships Concord's stock iOS limits. The probes are in `tool/ios_probe/`, with instructions in `.agents/commands.md`.

## Evidence

Everything here comes from an Apple silicon Mac running the iOS Simulator, with Concord `75f4014f`. It says nothing about battery use or the footprint of a real extension.

**Memory**, extension code without UI, replaying a profile shaped like the daily one (84 proxies, about 4,100 rules):

| Workload | Tailscale off | Tailscale on |
| --- | ---: | ---: |
| Idle | 6.3 MiB | 16.9 MiB |
| After tailnet traffic | — | 19.5 MiB |
| 32 direct and 64 tailnet connections | — | 21.8 MiB |

**What crossing the thresholds costs:**

- At 35 MiB, 5,000 UDP round trips took 216 ms of CPU, against 94 ms at the same footprint with the budget raised. No packets were lost.
- With 23 MiB of added memory, all 8 connections survived with Tailscale off (29.6 MiB). With it on (40.5 MiB), the watchdog closed all 9. In report-only mode all 9 survived.

**Engines**, Shadowsocks AES-128-GCM over loopback, medians of eight pairs against Mihomo v1.19.36:

| Metric | Concord | Mihomo |
| --- | ---: | ---: |
| Single-stream download | 3,815 Mbit/s | 757 Mbit/s |
| Peak memory of the test process | 26.4 MiB | 39.9 MiB |
| CPU per trial | 459 ms | 632 ms |
| Core start | 23.8 ms | 1.6 ms |

Without encryption, throughput was close.

**Tailnet CPU.** Tailscale used 0.04% of a core at idle. At 40 exchanges per second it caused about 2,700 wakeups per second, against 1,200 for standalone tsnet on the same direct path. A relay wasn't the cause. The evidence points to Go's scheduler monitor waking to reclaim resources after each call from Rust into Go.

## Open issues

- **The app's own Core gets the extension's budget.** `CorePlugin` calls `concord_start(nil)`, so the 38 MiB threshold applies to the whole app process, which also holds Flutter. The reference fork gives its app Core a larger budget. From the code, the watchdog could keep closing connections while the VPN is off, for example during proxy tests. Not observed or tested.
- Measure the signed extension's footprint on a phone. Reconsider the budget, or starting Tailscale on demand, if it regularly passes 32 MiB.
- Reducing tailnet wakeups needs a Concord change that doesn't slow bursts. A shared-memory outbound ring, like Concord's inbound one, is the candidate, and it belongs upstream.
