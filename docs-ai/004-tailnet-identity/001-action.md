# 004 — Tailscale identity and imported profiles: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-29 | Go overlay and login call | `0189ba5f` |
| 2026-12-29 | Import, consent, tailnet rules and restore behavior | `d975a55f` |
| 2026-12-29 | Explicit tailnet blocks kept on import | `ab322721` |

## Outcome & current state (as of 2026-12-29)

Import and key handling are in `lib/common/ios_profile.dart` and `lib/providers/actions/setup_tailnet.dart`; the rules are added in `lib/common/recipe.dart`.

## Deviations from plan

Import first removed every tailnet rule it recognized, including rules the user had written to block tailnet traffic. It now removes only rules that point at the imported node or the built-in Tailscale target. This preserves explicit blocks for export. In Rule mode with Tailscale enabled, the iOS recipe prepends its own `TAILSCALE` rules. Those match the same suffix and address ranges before the saved `REJECT` rules can take effect.

## Evidence

- **Simulator, disposable Headscale network.** Join, relaunch with the same identity, MagicDNS, IPv4, IPv6, an approved subnet and logout passed.
- **Simulator app.** After an import, the consent prompt appeared, the chosen name applied, and the synthetic key was not in the app's storage.
- **Tests.** `test/common/ios_profile_test.dart`, `test/views/ios_tailnet_import_test.dart`, `test/providers/ios_profile_refresh_test.dart` and `test/providers/ios_template_restore_test.dart`.

## Open issues

- Nothing here has been tested on a physical iPhone or a real tailnet.
- **IPv6 names may not resolve, and that isn't a bug here.** Tailscale answers `AAAA` for dual-stack peers only when the control server grants the node `magicdns-aaaa`. With it granted in the lab, the lookup worked end to end. Standalone tsnet behaves the same way.
- **The first packets to a peer can stall for about five seconds.** Upstream tsnet reproduced this alone, when one peer sent before the other knew its key.
