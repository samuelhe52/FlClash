# 005.005 — Keep Tailscale running with the VPN

The maintainer chose to keep upstream startup behavior. This supersedes [004](004-on-demand.md). When Tailscale is enabled, it starts with the VPN. Disabling Tailscale still leaves it off. The [transmit queue](003-shared-tx.md) reduces wakeups during traffic independently of when the node starts.

## Why keep it running

In the original iOS Simulator comparison at Concord `75f4014f`, enabling Tailscale raised idle footprint from about 6.3 to 16.9 MiB. Over a longer 68-second idle window, CPU rose from 0.002% to 0.043% of one core. The maintainer accepted that memory cost and the small idle CPU cost. The queue targets active traffic. It does not eliminate the memory needed for a running node.

In eight paired Simulator trials the [withdrawn implementation](004-on-demand.md) lowered the median footprint before first use from 16.82 to 6.44 MiB. The first MagicDNS lookup after a four-second wait rose from 0.41 ms to 3.99 s in the loopback lab. A real network can differ. The memory saving ended on first use.

Deferring a node required the fork to interpret tsnet login files, remember DNS and subnet ownership, and track changes during startup and restart. A new peer or route outside the saved claims could require a manual start. These changes overlapped the lifecycle refactor in upstream `5a175980`. Keeping the upstream lifecycle avoids maintaining those rules during syncs.

[Concord PR 6](https://github.com/samuelhe52/concord/pull/6) reverses both startup PRs and restores the tree at `f0a4ab87`. FlClash retains the upstream mesh API and the existing [one-use login](../004-tailnet-identity/000-plan.md) flow. The earlier draft introduced no shipped data migration.

## Open issues

Measure memory pressure, sustained wakeups and power on a physical iPhone. The Simulator figures cover the benchmark process. They cannot establish battery savings.
