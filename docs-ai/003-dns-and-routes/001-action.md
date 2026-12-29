# 003 — DNS and routes in the tunnel: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | System resolver, route planning and network monitoring | `620eebf4` |
| 2026-12-29 | DNS listener removed by the iOS recipe | `d975a55f` |
| 2026-12-29 | System DNS replies built in one buffer | `bd685473` |
| 2026-12-29 | First test on a physical iPhone: proxied traffic fails | — |

## Evidence

**Correction for Concord `75f4014f`.** This supersedes the earlier assumption at `b9dbf60d` that only Tailscale uses the in-process shortcut. With a matching listener configured, `Connector.local` can answer ordinary proxy DNS over plain UDP or TCP before opening a loopback socket. The engine test `the_first_health_check_reaches_a_node_named_through_the_cores_own_dns_listen` covers a proxy lookup. Removing the listener also removes that path. Testing an extension-only listener on a physical iPhone remains open.

- `test/ios/TunnelTests.swift` covers route planning around LAN and tailnet overlaps, and which network changes count as a move.
- `test/fixtures/sent_config/ios.yaml` pins the configuration the iOS recipe sends.
- The second bind of an occupied DNS port failed for both UDP and TCP with "Address already in use". This was reproduced on macOS, not on iOS.

## Open issues

### Proxied traffic fails on the iPhone

The profile under test points `proxy-server-nameserver` at its own `dns.listen` address. With the listener deleted, proxy hostnames would not resolve, which fits direct traffic working while every proxy fails. **This is a hypothesis.** To test it, override `proxy-server-nameserver` with ordinary upstream servers on the phone and retry.

If it holds, these constrain the fix:

- **Reverting the deletion restores the port conflict.** The app also starts the extension before it idles its own Core, so the conflict isn't limited to Control Center. `TunnelRun.reply` already withholds the profile digest when Concord reports a fault, which makes the app apply the profile again; that may recover a start made in the app. It can't help while the app is suspended.
- **Keeping the listener only in the extension avoids the conflict but may not fix resolution.** Concord answers its own listener's address in process only for Tailscale's own lookups (`local` in `concord/crates/dns/src/dialer.rs`, Concord `b9dbf60d`). Reading the code, an ordinary proxy lookup still opens a socket to `127.0.0.1`, which reportedly fails in the extension. Test this on a device before choosing it.
- **The app's Core has no listener either.** For such a profile, proxy tests with the VPN off would fail the same way.
- **Rewriting the nameserver in the recipe** would need no listener, but `.agents/rules.md` says the client passes on what the user wrote and refuses visibly what it can't honor.

No fix has been chosen.
