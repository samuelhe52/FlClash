# 003 — DNS and routes in the tunnel: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | System resolver, route planning and network monitoring | `620eebf4` |
| 2026-12-29 | DNS listener removed by the iOS recipe | `d975a55f` |
| 2026-12-29 | System DNS replies built in one buffer | `bd685473` |
| 2026-12-29 | First test on a physical iPhone: proxied traffic fails | — |

## Evidence

- **Concord `b9dbf60d` and `75f4014f`.** With a matching listener configured, `Connector.local` can answer ordinary proxy DNS over plain UDP or TCP before opening a loopback socket. The engine test `the_first_health_check_reaches_a_node_named_through_the_cores_own_dns_listen` covers a proxy lookup. Removing the listener also removes that path. Testing an extension-only listener on a physical iPhone remains open.
- `test/ios/TunnelTests.swift` covers route planning around LAN and tailnet overlaps, and which network changes count as a move.
- `test/fixtures/sent_config/ios.yaml` pins the configuration the iOS recipe sends.
- The second bind of an occupied DNS port failed for both UDP and TCP with "Address already in use". This was reproduced on macOS, not on iOS.

## Proxy resolution

The first iPhone test recorded 22 direct connections and no proxied ones. The subscription pointed `proxy-server-nameserver` at its own listener, which the iOS recipe removed. An empty proxy nameserver list restored traffic on the phone. The [decision and follow-up](002-proxy-dns.md) explain when FlClash can apply the same behavior automatically.

## Open issues

Verify the automatic change on a physical iPhone with the override removed. The extension replays the last accepted profile, so the app must apply a new one first.
