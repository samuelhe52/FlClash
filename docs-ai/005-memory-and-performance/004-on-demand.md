# 005.004 — Defer eligible iOS Tailscale nodes

Upstream `75f4014f` started Tailscale with the VPN. [FlClash PR 10](https://github.com/samuelhe52/FlClash/pull/10) selects Concord `2bbce6cf` with [deferred startup](https://github.com/samuelhe52/concord/pull/2).

The maintainer reversed the always-on choice when authorizing the [Concord fork](../001-ios-port/002-concord-fork.md). The trade-off is a delay on first use in exchange for keeping Go unloaded while an eligible tunnel serves ordinary traffic. After a wake the node stays up until stopped.

The following boundaries are implementation choices in Concord fork PR 2 and FlClash PR 10.

- A matching, persistent outbound node can wait on resume. A first join, missing saved login, incompatible settings, an ephemeral node, a configured auth key, an exit node or inbound service needs immediate startup. An old installation can need an eager start to record its first usable map. The engine checks that the selected profile in the vendored tsnet file is signed in and that its stable node ID matches the saved map. Restoring one file without the other can otherwise make a replacement node wait on the wrong routes. An unknown format or a store over 1 MiB goes through tsnet directly. Only tsnet can confirm that the login is still valid.
- Remember which DNS names, peer addresses and routes need validation. A matching request starts one node and waits for the live map. Cached claims cannot authorize delivery. Keep guarded routes in the tunnel while the stack starts, even if a new map arrives first. Filter out overlapping local links as the network changes, including during a failed wake. A proxy server named by MagicDNS must choose Tailscale before resolving its name. Otherwise the first TCP dial can keep a device socket after the lookup wakes the node.
- `mesh.status` and `mesh.watch` can show `onDemand` without loading Go. Start in the detail screen calls `mesh.wake`. A pending approved import may wake the matching profile revision so that login can proceed. The [one-use key rule](../004-tailnet-identity/000-plan.md) still applies.

## First-use cost

In the [eight Simulator pairs](003-shared-tx.md#simulator-comparison), the median process footprint after four seconds fell from 16.82 to 6.44 MiB. CPU over that interval fell from 37.35 to 0.17 ms. That interval includes asynchronous startup. After the wait, the first MagicDNS A lookup took a median 0.41 ms with eager startup and 3.99 s on demand. The loader check found Go absent before every deferred lookup. The savings last until the node wakes.

## Open issues

The reserved Tailscale IPv6 range can trigger validation for a new peer. IPv4 carrier-grade NAT space is shared with other networks. New IPv4 peers, subnets and DNS zones outside the saved claims may need a manual start before discovery. Measure first use on a physical iPhone and a real control network. A loopback lab includes relay discovery and can spend several seconds waiting for Tailscale's network check.
