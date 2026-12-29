# 005.003 — Hand outbound packets to the Tailscale reader

The FlClash submodule moved from upstream `75f4014f` to the fork at `ef82cdbf`. It includes [shared TX](https://github.com/samuelhe52/concord/pull/1) merged at `7da8d2bd`. [Startup stays with the VPN](005-always-on.md).

The maintainer asked for a shared outbound ring. The original inbound ring already let Rust read batches from Go. In the other direction each `cts_send` entered Go from a Rust thread, including when traffic was sparse. The measurements in [the action log](001-action.md#evidence) implicate Go's scheduler monitor.

Concord fork PR 1 keeps the packet data in a bounded queue. Only a parked reader needs a signal. The implementation uses a pipe for sparse arrivals. During sustained traffic, a direct wake avoids the extra trip through the pipe. The crossover follows Go 1.27.3's 10 ms maximum monitor sleep. A reader already waiting for a direct wake may receive one after traffic goes quiet. The next wait uses the pipe. This avoids a timer just to change modes.

A notification conveys no ownership of a packet. A delayed producer can signal after the reader consumed its batch and parked again. The reader must recheck the published cursor after every wake. The delayed-wake regression exercises this ordering.

The iOS host wraps the Go archive in a dynamic framework. The loader requires both `cts_start_tx_v1` and `cts_wake_tx_v1` for this path. An older ABI 13 library retains the original send path. Verify both exports after a packaging change and repeat [the paired comparison](002-tailnet-lab.md). The earlier relay prototype improved paced traffic but cost 16% more CPU in bursts.
