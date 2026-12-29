# 005.004 — Defer eligible iOS Tailscale nodes

**Superseded by [005](005-always-on.md).** The experiment reached the Concord fork in [PR 2](https://github.com/samuelhe52/concord/pull/2) and [PR 5](https://github.com/samuelhe52/concord/pull/5). The [FlClash draft](https://github.com/samuelhe52/FlClash/pull/10) never merged. The rest of this entry describes that experiment.

The maintainer reversed the always-on choice when authorizing the [Concord fork](../001-ios-port/002-concord-fork.md). The trade-off is a delay on first use in exchange for keeping Go unloaded while an eligible tunnel serves ordinary traffic. After a wake the node stays up until stopped.

The following boundaries are implementation choices in Concord fork PR 2 and FlClash PR 10.

- A matching, persistent outbound node can wait on resume. A first join, missing saved login, incompatible settings, an ephemeral node, a configured auth key, an exit node or inbound service needs immediate startup. An old installation can need an eager start to record its first usable map.
- Remember which DNS names, peer addresses and routes need validation. A matching request starts one node and waits for the live map. Cached claims cannot authorize delivery. Keep guarded routes in the tunnel while the stack starts, even if a new map arrives first. Filter out overlapping local links as the network changes.
- `mesh.status` and `mesh.watch` can show `onDemand` without loading Go. Start in the detail screen calls `mesh.wake`. A pending approved import may wake the matching profile revision so that login can proceed. The [one-use key rule](../004-tailnet-identity/000-plan.md) still applies.

## Limitations of the experiment

The reserved Tailscale IPv6 range can trigger validation for a new peer. IPv4 carrier-grade NAT space is shared with other networks. New IPv4 peers, subnets and DNS zones outside the saved claims may need a manual start before discovery. Measure first use on a physical iPhone and a real control network. A loopback lab includes relay discovery and can spend several seconds waiting for Tailscale's network check.
