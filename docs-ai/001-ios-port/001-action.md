# 001 — Port iOS on top of upstream: Action Log

## Timeline

All eight fork pull requests were merged on 2026-12-29, on top of upstream `3bd22c49`.

| Slice | Change | Ref |
| --- | --- | --- |
| Toolchain | Rust target selection by SDK; Concord and Tailscale frameworks | Fork PR 1: `ed5fe95b`, `0189ba5f` |
| Tunnel | Packet tunnel, VPN controller, Control Center control | Fork PR 2: `620eebf4`, `c6dd4ba7` |
| Probes | Engine, tailnet and signed-device experiments | Fork PRs 3 and 7: `79fce8a6`, `b5c2f787`, `67d5918e`, `361261fb` |
| Profiles | Profile import, consent, iOS recipe | Fork PR 4: `d75967b0`, `d975a55f`, `ab322721` |
| Backend | Flutter transport and dashboard state | Fork PR 5: `cc7128a8`, `009e005a` |
| Integration | Xcode project, packaging, Simulator test | Fork PR 6: `995b0410`, `a324eb5e` |
| DNS replies | System DNS replies built in one buffer | Fork PR 8: `bd685473` |

## Outcome & current state (as of 2026-12-29)

`make package-ios` builds Simulator, unsigned and development-signed apps. The iOS section of `.agents/commands.md` has the commands and the signing setup.

| Check | Platform | Result |
| --- | --- | --- |
| Profile import, offline replay, selection, DNS packets, IPC, restart | Simulator, without a system VPN | Passed |
| Signed install, profile import, VPN start | Physical iPhone | Passed |
| Direct traffic | Physical iPhone | Works |
| Proxied traffic | Physical iPhone | **Fails** |

## Open issues

- Proxied traffic fails on the physical iPhone. The first test recorded 22 direct connections and no proxied ones. The leading suspect is the DNS listener removal in [003](../003-dns-and-routes/001-action.md#open-issues); it is unproven.
- Not yet tested on a device: DNS leaks, IPv6, Tailscale routing, Wi-Fi and cellular handoff, sleep, long background runs, Settings and Control Center, memory and battery.
- FlClash has not been compared with Clash Mi. Only the engines were compared; see [005](../005-memory-and-performance/000-plan.md).
