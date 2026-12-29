# 005.003 — Hand outbound packets to the Tailscale reader

**Integration pending.** The host still pins upstream `75f4014f`, which sends through `cts_send`. [FlClash PR 10](https://github.com/samuelhe52/FlClash/pull/10) will select the fork with [shared TX](https://github.com/samuelhe52/concord/pull/1) (implementation at `9477b62e`).

The maintainer asked for a shared outbound ring. The original inbound ring already let Rust read batches from Go. In the other direction each `cts_send` entered Go from a Rust thread, including when traffic was sparse. The measurements in [the action log](001-action.md#evidence) implicate Go's scheduler monitor.

Concord fork PR 1 keeps the packet data in a bounded queue. Only a parked reader needs a signal. The implementation uses a pipe for sparse arrivals. During sustained traffic, a direct wake avoids the extra trip through the pipe. The crossover follows Go 1.27.3's 10 ms maximum monitor sleep. There is no polling timer.

A notification conveys no ownership of a packet. A delayed producer can signal after the reader consumed its batch and parked again. The reader must recheck the published cursor after every wake. The delayed-wake regression exercises this ordering.

The iOS host wraps the Go archive in a dynamic framework. The loader requires both `cts_start_tx_v1` and `cts_wake_tx_v1` for this path. An older ABI 13 library retains the original send path. Verify both exports after a packaging change and repeat [the paired comparison](002-tailnet-lab.md). The earlier relay prototype improved paced traffic but cost 16% more CPU in bursts.
