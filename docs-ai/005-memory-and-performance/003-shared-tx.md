# 005.003 — Hand outbound packets to the Tailscale reader

[FlClash PR 10](https://github.com/samuelhe52/FlClash/pull/10) replaced upstream `75f4014f` with the fork at `98c52420`, including [shared TX](https://github.com/samuelhe52/concord/pull/1) merged at `7da8d2bd`.

The maintainer asked for a shared outbound ring. The original inbound ring already let Rust read batches from Go. In the other direction each `cts_send` entered Go from a Rust thread, including when traffic was sparse. The measurements in [the action log](001-action.md#evidence) implicate Go's scheduler monitor.

Concord fork PR 1 keeps the packet data in a bounded queue. Only a parked reader needs a signal. The implementation uses a pipe for sparse arrivals. During sustained traffic, a direct wake avoids the extra trip through the pipe. The crossover follows Go 1.27.3's 10 ms maximum monitor sleep. A reader already waiting for a direct wake may receive one after traffic goes quiet. The next wait uses the pipe. This avoids a timer just to change modes.

A notification conveys no ownership of a packet. A delayed producer can signal after the reader consumed its batch and parked again. The reader must recheck the published cursor after every wake. The delayed-wake regression exercises this ordering.

The iOS host wraps the Go archive in a dynamic framework. The loader requires both `cts_start_tx_v1` and `cts_wake_tx_v1` for this path. An older ABI 13 library retains the original send path. Verify both exports after a packaging change and repeat [the paired comparison](002-tailnet-lab.md). The earlier relay prototype improved paced traffic but cost 16% more CPU in bursts.

## Simulator comparison

The headless arm64 iOS 27.3 Simulator probe at FlClash `1c17cc5f` compared upstream `75f4014f` with the combined candidate (TX `a2d113b4`, deferred startup `5653ae71`, dependency backport `16305f35`). This preceded the last saved-login and interrupted-start fixes. Eight pairs alternated which build went first. All 16 trials kept direct paths and nominal thermal states.

At 40 echoes/s the median interrupt rate fell from 2,656 to 813/s. The paired geometric mean change was −69.5% (95% interval −71.4% to −67.4%). CPU time per echo fell 18.6% (−29.1% to −6.4%). Intervals use a paired t calculation on log ratios. CPU includes the driver and the core in the same process.

Continuous traffic was more variable. Median throughput was 144 versus 138 Mbit/s and median p99 round trip was 408 versus 410 µs. The intervals for throughput (−18% to +17%) and CPU per echo (−12% to +18%) span both gains and losses. This cannot establish burst parity or predict battery life on a phone.
