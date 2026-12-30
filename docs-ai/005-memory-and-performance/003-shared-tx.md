# 005.003 — Hand outbound packets to the Tailscale reader

The FlClash submodule moved from upstream `75f4014f` to the fork at `ef82cdbf`. It includes [shared TX](https://github.com/samuelhe52/concord/pull/1) merged at `7da8d2bd`. [Startup stays with the VPN](005-always-on.md).

The maintainer asked for a shared outbound ring. The original inbound ring already let Rust read batches from Go. In the other direction each `cts_send` entered Go from a Rust thread, including when traffic was sparse. The measurements in [the action log](001-action.md#evidence) implicate Go's scheduler monitor.

Concord fork PR 1 keeps the packet data in a bounded queue. Only a parked reader needs a signal. The implementation uses a pipe for sparse arrivals. During sustained traffic, a direct wake avoids the extra trip through the pipe. The crossover follows Go 1.27.3's 10 ms maximum monitor sleep. A reader already waiting for a direct wake may receive one after traffic goes quiet. The next wait uses the pipe. This avoids a timer just to change modes.

A notification conveys no ownership of a packet. A delayed producer can signal after the reader consumed its batch and parked again. The reader must recheck the published cursor after every wake. The delayed-wake regression exercises this ordering.

## Platform scope

**Only iOS production builds use shared TX.** In `concord/crates/tsnet/src/lib.rs`, Rust probes for `cts_start_tx_v1` and `cts_wake_tx_v1` on Apple targets. Go builds both exports only with `ios || ctstest` in `concord/crates/tsnet/go/tx_shared.go`. The test tag lets other hosts exercise the reader. A normal macOS build lacks the exports and falls back to `cts_send`. Android, Linux and Windows use `cts_send` without probing.

The fork records no explicit reason for choosing iOS alone. The [Simulator comparison](#simulator-comparison) and [iPhone samples](006-iphone-baseline.md) cover only iOS. They establish neither a benefit elsewhere nor a technical requirement for iOS.

The iOS host wraps the Go archive in a dynamic framework. Verify both exports after packaging changes: if either is missing, the loader uses `cts_send`, as it does with an older ABI 13 library. Before enabling another target, verify that its packaged build selects shared TX and repeat the [paired comparison](002-tailnet-lab.md) there. Check paced wakeups and tail latency alongside burst CPU and throughput. An earlier relay prototype reduced paced wakeups but cost 16% more CPU in bursts.

## Simulator comparison

The headless arm64 iOS 27.3 Simulator probe at FlClash `ec5082a9` compared upstream `75f4014f` and the merged fork at `ef82cdbf`. Both started Tailscale with the VPN. Each [trial](002-tailnet-lab.md) enrolled in a local Headscale lab, restarted the process, checked the saved identity and measured the first MagicDNS A lookup before the traffic windows. The order alternated within each series.

All eight primary pairs used direct paths, reported nominal thermal conditions and loaded Go before the first lookup. The median lookup took 0.47 ms upstream and 0.34 ms on the fork. Median footprint after four seconds was 16.80 and 17.02 MiB respectively. This window includes asynchronous startup.

At 40 TCP echoes per second with 4 KiB payloads, median interrupt wakeups fell from 2,660 to 864 per second. The paired change was −67.6% (95% interval −68.5% to −66.7%). CPU time per echo changed by −5.7% (−15.7% to +5.5%). In continuous traffic, throughput changed by +2.1% (−6.9% to +12.0%) and CPU per echo by +3.3% (−3.3% to +10.2%). These estimates use geometric means of paired ratios and t intervals on their logarithms.

Other Flutter tests and an iOS build overlapped the primary series. Paced p99 round trip rose from 1.52 to 2.98 ms. Excluding the first pair, which overlapped a CPU spike, left the wakeup change at −67.9% but widened the interval for the p99 change to include zero.

Four additional pairs ran after those jobs finished. All eight trials used direct paths and reported nominal thermal conditions. Paced wakeups fell from 2,671 to 920 per second (−65.5%, 95% interval −66.4% to −64.7%). CPU time per echo fell 8.9% (−14.0% to −3.5%). Paced p99 moved from 4.42 to 2.90 ms, with a wide interval for the paired change (−80.8% to +210.0%). Burst throughput changed by −2.4% (−9.9% to +5.8%).

Both series show fewer wakeups during paced traffic. The p99 results disagree, and the burst measurements cannot establish parity. CPU and wakeups include the probe and core in one process. Battery savings on an iPhone remain unverified.
