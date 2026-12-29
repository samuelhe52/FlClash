# 001 — Port iOS on top of upstream: Plan

| | |
| --- | --- |
| **Status** | Implemented ([action](001-action.md)) |
| **Anchor date** | 2026-12-29 |
| **Related** | [002](../002-tunnel-lifecycle/000-plan.md), [003](../003-dns-and-routes/000-plan.md), [004](../004-tailnet-identity/000-plan.md), [005](../005-memory-and-performance/000-plan.md) |

## Background

The maintainer wanted FlClash on their own iPhone. Upstream has no iOS app, and its author had said none was planned. The missing piece had been the core, and that changed on 2026-12-20, when Concord gained an iOS library (`concord/bins/ios`, Concord `6cb74b69`) with a C ABI, inherited TUN descriptors, socket IPC and iOS resource limits. What remained was the app host, the Network Extension, the Flutter backend and packaging.

Two iOS forks already existed. Neither was a suitable base:

| Reference (revision inspected) | Used for | Why it isn't the base |
| --- | --- | --- |
| Arispex/FlClash (`26ee20c7`, same Concord revision as ours) | Primary reference; build, host and tunnel code adapted under GPL-3.0 | Patches Concord heavily, adds scripting and MITM, and changes the UI. |
| chenx-dust/FlClash-Patched (`4bfd227c`) | Rejecting superseded VPN requests | Go core, tailored to its author, hundreds of commits behind upstream. |
| KaringX/clashmi (`c1318619`) | Network monitoring and Control Center behavior | A different app on a Go core. Parts of its build are not public. |

## Goals

- A personal build that keeps upstream's Flutter UI and can keep merging upstream.
- The maintainer's daily profile and embedded Tailscale working in one VPN.
- Non-goals: App Store distribution, JavaScript overrides, HTTPS decryption (MITM), a native UI.

## Alternatives & decisions

| Choice | Decided by | Reason |
| --- | --- | --- |
| Build on upstream `main`, not on a fork. | Maintainer | The forks follow their authors' preferences and lag behind upstream. |
| Use upstream's pinned Concord revision with no source changes. Superseded by [002](002-concord-fork.md). | Implementation | A core fork has to be maintained at every upstream merge. Change this only when stock Concord demonstrably can't meet a requirement. |
| Leave out JavaScript and MITM, and hide their settings on iOS. | Maintainer, who uses neither | Concord's iOS build disables both. The reference fork's work to restore them accounts for much of its complexity and memory use. A profile bound to a script loads without it on iOS. |
| Leave out the reference fork's custom allocator, Go memory overrides and raised memory budget. | Maintainer: measure first | See [005](../005-memory-and-performance/000-plan.md). |
| Find the `utun` descriptor by scanning the extension's open descriptors (`flc_utun_fd`). | Maintainer accepted undocumented system behavior | Concord reads packets directly, with no Swift copy per packet. All three reference apps bypass the documented packet API too. An iOS update could break this; it is isolated in `ios/Shared/System.c`. |
| For stability questions, prefer Clash Mi's behavior to the two forks', without assuming it is right. | Maintainer | The maintainer considers it the most mature of the three, but has seen stability problems in it too. |
| Keep iOS code in `ios/`, `lib/core/ios/` and iOS-named files, and gate shared code on the platform. | Implementation | Keeps upstream merges tractable. |
| Test on Simulator first and treat device results separately. | Maintainer | Simulator can't run a packet tunnel. |

## Upstream seams

Merging upstream can break these without a conflict. Recheck them after each merge.

| Seam | What it depends on |
| --- | --- |
| `ios/Core/tsnet_overlay.py` | One exact condition in Tailscale's DNS manager, and the internals `tailnet_login.go` calls in Concord's Go module. The build stops if the condition changes; see [004](../004-tailnet-identity/000-plan.md). |
| `ios/Shared/TunnelPlan.swift` | The layout of Concord's `accepted.json` and its body file, which are not a public interface. |
| `ios/Shared/Concord.h` | A hand-written copy of Concord's C ABI. |
| `ios/PacketTunnel/IPCProtocol.swift`, `lib/core/desktop/ipc_auth.dart` | Concord's IPC handshake. |
| `tool/build_ios_core.sh` | The exact Go toolchain in Concord's `go.mod`, and the CA bundle checksum in the release workflow. |

## Amendments

- 2026-12-29 · [Maintaining a compatible Concord fork](002-concord-fork.md)
