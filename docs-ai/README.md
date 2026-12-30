# iOS fork decision records

Why this fork's iOS port is built the way it is, and where it departs from upstream FlClash. Everything inherited from upstream is out of scope. Follow the [workflow](workflow.md) when adding or changing a record.

Entries 001–005 were backfilled on 2026-12-29 from the fork's pull requests, commits, code comments and session logs. Their test results are the ones reported when the work was done; nothing was rerun for the backfill.

| ID | Anchor date | Topic / plan | Status | Outcome |
| --- | --- | --- | --- | --- |
| 001 | 2026-12-29 | [Port iOS on top of upstream](001-ios-port/000-plan.md) | Implemented; proxied traffic works on a physical iPhone | [Action](001-ios-port/001-action.md) |
| 002 | 2026-12-29 | [Tunnel ownership and lifecycle](002-tunnel-lifecycle/000-plan.md) | Implemented; [handoff observed on iPhone](002-tunnel-lifecycle/002-host-path.md), refresh fix confirmed there; sleep and recovery time untested | [Action](002-tunnel-lifecycle/001-action.md) |
| 003 | 2026-12-29 | [DNS and routes in the tunnel](003-dns-and-routes/000-plan.md) | Implemented; [automatic proxy DNS fix](003-dns-and-routes/002-proxy-dns.md) confirmed on iPhone | [Action](003-dns-and-routes/001-action.md) |
| 004 | 2026-12-29 | [Tailscale identity and imported profiles](004-tailnet-identity/000-plan.md) | Implemented; untested on a device | [Action](004-tailnet-identity/001-action.md) |
| 005 | 2026-12-29 | [Memory limits and performance](005-memory-and-performance/000-plan.md) | Implemented; [iPhone samples](005-memory-and-performance/006-iphone-baseline.md) before and after the shared transmit queue | [Action](005-memory-and-performance/001-action.md) |

## Find a decision

| Question | Record |
| --- | --- |
| Why is a profile's `dns.listen` removed on iOS? | [003](003-dns-and-routes/000-plan.md#the-dns-listener) |
| Why can proxies fail on iOS while direct traffic works? | [003.002](003-dns-and-routes/002-proxy-dns.md) |
| Why does nothing restart the VPN after iOS stops it? | [002](002-tunnel-lifecycle/000-plan.md) |
| Why is there no JavaScript or HTTPS decryption on iOS? | [001](001-ios-port/000-plan.md) |
| Why isn't the Tailscale auth key saved with the profile? | [004](004-tailnet-identity/000-plan.md) |
| When does Tailscale start? | [005.005](005-memory-and-performance/005-always-on.md) |
| Why do we maintain a Concord fork? | [001.002](001-ios-port/002-concord-fork.md) |
| How do we compare tailnet wakeups and burst CPU? | [005.002](005-memory-and-performance/002-tailnet-lab.md) |
| Does the Tailscale wakeup optimization also run on macOS? | [005.003](005-memory-and-performance/003-shared-tx.md#platform-scope) |
| What should be rechecked after merging upstream? | [001](001-ios-port/000-plan.md#upstream-seams) |
