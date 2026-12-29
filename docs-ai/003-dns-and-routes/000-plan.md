# 003 — DNS and routes in the tunnel: Plan

| | |
| --- | --- |
| **Status** | Implemented ([action](001-action.md)), [proxy DNS](002-proxy-dns.md) confirmed on iPhone |
| **Anchor date** | 2026-12-29 |
| **Related** | [002](../002-tunnel-lifecycle/000-plan.md), [004](../004-tailnet-identity/000-plan.md) |

## Background

Once the VPN is up, iOS reports the tunnel's own resolver as the system DNS. A Core that used it for its upstream lookups would query itself. The VPN's route list also has to serve the LAN, the tailnet and networks that change underneath it.

## The DNS listener

**Decision.** The iOS recipe deletes `dns.listen` and `dns.listen-routing-mark` from every profile, trusted or not, and hides both settings (`_iosDnsEntries`, `iosUnsupportedDnsKeys`). Apps are unaffected, because the tunnel answers their DNS itself.

**Whose decision.** Ours, made in fork PR 4 after a review of the tunnel. Upstream keeps `dns.listen`, even for untrusted subscriptions: Concord `75f4014f` and FlClash `16ffb0a3` restored it on 2026-12-21 after a one-day removal. The reference fork keeps it too.

**Reason.** Concord opens the listener when a profile is applied, not when the engine starts. If the app has applied a profile and iOS then suspends it, the app still holds the port and can't release it. A VPN started from Control Center would find the port taken.

**What it missed.** A profile can use its own listener as an upstream, for example `proxy-server-nameserver: 127.0.0.1:PORT` beside `dns.listen: 0.0.0.0:PORT`. Deleting the listener left that reference pointing to an absent resolver. [003.002](002-proxy-dns.md) handles a single self-reference while keeping the port closed.

## Other decisions

| Choice | Decided by | Reason |
| --- | --- | --- |
| Resolve system DNS through a small server in the extension that asks DNS-SD (`SystemResolver`). | Adapted from the reference fork | DNS-SD queries from the extension use the physical network even while the system resolver names the tunnel. |
| Bind that server to `::1`. | Adapted from the reference fork | Its author found that Concord's connected IPv4 sockets can't send to `127.0.0.1` inside the extension. We have not reproduced this ourselves. |
| Always route the tailnet ranges into the tunnel and cut them out of the private-network exclusions. | Implementation | FlClash's default exclusions include `fc00::/7`, which contains Tailscale's IPv6 range. |
| Route accepted subnets into the tunnel, except those that overlap a network the phone is on. | Implementation | The LAN the phone is connected to has to stay reachable. |
| Leave out Clash Mi's broad exclusion of Apple's addresses. | Implementation | Reason not recorded. Clash Mi's documentation reports push notification problems, so recheck this if notifications fail. |
| Install ordinary IPv6 routes only when Concord enables IPv6 and the physical network routes it. | Implementation | A local IPv6 address alone doesn't mean IPv6 works. The tunnel subnet, reserved tailnet range and eligible accepted IPv6 subnets are independent of both checks. |
| Reset connections only when the physical network really changes: another interface, or another gateway or subnet on the same one. | Implementation, with Clash Mi as reference | Two Wi-Fi networks share an interface name. A DNS change alone shouldn't drop connections. |

## Validation and acceptance criteria

On a physical iPhone: proxied HTTPS and UDP use the expected exit, no DNS or IPv6 bypasses the tunnel, a tailnet peer resolves by name, and an overlapping LAN stays direct.

## Amendments

- 2026-12-29 — [Resolve a proxy through the profile’s own DNS on iOS](002-proxy-dns.md).
- 2026-12-29 — [Use app settings for the iOS tunnel across profiles](003-tunnel-settings.md).
