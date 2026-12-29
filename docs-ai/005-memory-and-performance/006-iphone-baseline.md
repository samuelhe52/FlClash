# 005.006 — iPhone baseline before the shared transmit queue

First CPU and memory samples of the signed extension on a phone, taken 2026-12-29 at the maintainer's request. The FlClash build was `7ca19cb5` with upstream Concord `75f4014f`. It predates the [shared transmit queue](003-shared-tx.md), so these figures are the "before" side of a device comparison.

**Method.** iPhone 16 Pro, iOS 27.3.1, release build with development signing. Instruments' Activity Monitor template recorded all processes about once a second. The maintainer switched apps and generated the traffic by hand. Clash Mi was the comparison; its version was not recorded. There was one run per row. CPU is a share of one core. Network figures cover the whole phone.

| Workload | Extension | Length | CPU, median | CPU, peak | CPU time | Footprint | Idle wakeups |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Light traffic | FlClash | 30 s | 0.1% | 1.1% | 0.04 s | 18.5–18.6 MiB | 12/s |
| Light traffic, app closed | FlClash | 10 s | <0.1% | 0.2% | 0.005 s | 17.0–18.4 MiB | — |
| Just switched on, light traffic | Clash Mi | 10 s | 0.2% | 8.8% | 0.17 s | 16.9–18.1 MiB | — |
| YouTube | FlClash | 20 s | see below | 6.6% | 0.38 s | 16.5–16.8 MiB | — |
| YouTube | Clash Mi | 20 s | see below | 18.9% | 1.69 s | 20.5–20.7 MiB | — |
| Tailscale in use | FlClash | 10 s | 1.1% | 1.9% | 0.12 s | 20.5–20.8 MiB | 340/s |
| Tailscale in use | Clash Mi | 10 s | 1.4% | 2.1% | 0.15 s | 22.7 MiB | 520/s |

**YouTube.** FlClash received about 17 MiB in bursts near 2.4 MiB/s and averaged 4.6% CPU while downloading, or roughly 0.02 s of CPU per MiB. Clash Mi received about 12 MiB in a steadier stream near 0.9 MiB/s and averaged 12%, or roughly 0.14 s per MiB. Bursts are usually cheaper per byte, so the ratio is not a fair measure of the engines.

**Tailscale.** Both runs received 75–80 KiB/s. The high wakeup rate is not specific to FlClash. The maintainer was running commands on a remote host over SSH through the tailnet. The commands and their output were not controlled.

**The app.** In the 30 s run the FlClash app used about 1% CPU at rest and 10–37% during a 12 s active period of unknown cause. Its footprint ranged from 225 to 297 MiB. Suspended, it used no CPU and 14 MiB.

## Reading these figures

- The extension stayed below 21 MiB, well under the 32 MiB at which stock Concord [starts releasing memory](000-plan.md#background). Sustained load was not tested.
- The node, protocol, rules and video quality were not confirmed to match between the apps. Whether Tailscale was connected in the other workloads was not recorded.
- Activity Monitor's idle wakeups may not match the interrupt wakeups the [Simulator probe](002-tailnet-lab.md) reports. Compare them only with other Activity Monitor samples.
- Nothing here measures battery use.

## With the shared transmit queue

FlClash `01183222` with Concord `ef82cdbf`, same phone and method, one 30 s run on 2026-12-29. An SSH session over the tailnet printed the date in a loop with a 0.1 s pause.

| CPU, median | CPU, peak | CPU time | Footprint | Idle wakeups |
| ---: | ---: | ---: | ---: | ---: |
| 1.0% | 2.0% | 0.33 s | 16.5–16.8 MiB | 108/s (87–185 between samples) |

Wakeups were about 68% below the 340/s baseline, in line with the [Simulator comparison](003-shared-tx.md#simulator-comparison). CPU barely changed. The baseline session was typed by hand for 10 s, so the workloads differ and the size of the drop is provisional. Footprint was about 4 MiB lower, which one run on a recently started extension cannot attribute to the change.

## Next

Run the same loop on the old build, or on Clash Mi, for a matched comparison. Also sample with Tailscale connected but unused and the phone locked, and during a sustained download.
