# 005 — Memory limits and performance: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | Engine and tailnet probes, signed-device experiment | `79fce8a6`, `b5c2f787`, `67d5918e` |
| 2026-12-29 | Relay setting passed at launch in the lab | `361261fb` |
| 2026-12-29 | Memory, watchdog and tailnet CPU investigations | No code change |
| 2026-12-29 | [First samples on a physical iPhone](006-iphone-baseline.md) | No code change |

## Outcome & current state (as of 2026-12-29)

The app ships Concord's stock iOS limits. The probes are in `tool/ios_probe/`, with instructions in `.agents/commands.md`.

## Evidence

Everything in this section comes from an Apple silicon Mac running the iOS Simulator, with Concord `75f4014f`. It says nothing about battery use or the footprint of a real extension.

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

- **The app's own Core gets the extension's budget.** `CorePlugin` calls `concord_start(nil)`, which selects the stock 38 MiB threshold. At Concord `75f4014f`, `sync_watchdog` requires a running engine. The ordinary VPN-off path opens and configures the app Core without starting the engine, so the watchdog stays inactive during those proxy tests.
- The [first iPhone samples](006-iphone-baseline.md) stayed below 21 MiB. Measure the signed extension under sustained load. Reconsider the budget if it regularly passes 32 MiB. The maintainer retained startup with the VPN in [005](005-always-on.md).
- [003](003-shared-tx.md) records the outbound queue selected for the fork. Recheck burst CPU and latency when updating Go.
