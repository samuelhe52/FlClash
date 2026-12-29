# 004 — Tailscale identity and imported profiles: Plan

| | |
| --- | --- |
| **Status** | Implemented ([action](001-action.md)) |
| **Anchor date** | 2026-12-29 |
| **Related** | [002](../002-tunnel-lifecycle/000-plan.md), [003](../003-dns-and-routes/000-plan.md), [005](../005-memory-and-performance/000-plan.md) |

## Background

The maintainer's daily profile is generated YAML: a subscription plus a Mihomo proxy of type `tailscale`, with an auth key and three routing rules. Concord [sets that proxy aside with a warning](003-mihomo-import.md) and runs Tailscale through its own `mesh` setting, which FlClash manages. iOS also can't run a second VPN beside FlClash, so the tailnet has to work inside it.

The maintainer asked for both paths: import the generated YAML, or sign in from the app with a chosen device name.

## Alternatives & decisions

All are implementation choices unless marked.

| Choice | Reason |
| --- | --- |
| Accept the generated YAML as well as in-app sign-in with a chosen hostname (maintainer). | The proposed default was in-app sign-in only. |
| Never save the auth key. Send it once to the running tunnel through a separate login call, `flc_login_tailnet`. | Concord saves the accepted profile for offline replay, so a key passed through the profile would be saved too. |
| Accept that login only for a signed-out, persistent node whose hostname and control server match. | A key imported for one identity must not enroll another. |
| Discard a pending key when the profile, its content or the Tailscale settings change, or the app closes. | The user approved those exact settings. |
| Show the settings and ask before enabling Tailscale. Automatic refreshes and backup restores never enroll a device. | A subscription provider controls its profile and could otherwise add the phone to a tailnet. |
| Keep this device's Tailscale settings when restoring a backup. | They identify a node, and the backup may come from another device. |
| Reject a profile that uses the Tailscale proxy outside the three known rules, or that still holds a key after import. | Dropping an unknown reference would silently change its routing. YAML parser messages are suppressed because they can quote the line with the key. |
| Put the three tailnet rules before all others, and send them to `REJECT` while Tailscale is off. | Tailnet traffic must not leave through an ordinary proxy. Only Rule mode applies rules, so the app warns in Direct and Global modes. |
| Add real-address exemptions for `tailscale.com` and `tailscale.io` in `blacklist` and `rule` filter modes. In `whitelist` mode the profile can still assign fake IPs. | Reason not recorded. The plan required the node to see the control server's real address. |
| Accept subnet routes by default on iOS. | Matches the maintainer's daily configuration. |
| Warn about process rules with a count, and leave them in the profile. Keeping standalone rules active is superseded by [002](002-process-rules.md). | iOS can't tell Concord which app opened a connection. The next matching rule decides, and the user should know. |

## Changes to Tailscale

`ios/Core/tsnet_overlay.py` changes two things through a Go build overlay, leaving the submodule untouched:

- **DNS manager.** Embedded Tailscale has no system resolver to read on iOS, and Tailscale then refuses its MagicDNS configuration. That also keeps a signed-in node from publishing accepted subnet routes. The overlay lets the iOS no-op resolver scope DNS without a base configuration, and no other platform's.
- **Login.** It adds the exported `flc_login_tailnet`.

`CONCORD_TSNET_LIB` must be set before Concord first loads the library, because Concord caches a failed load.

## Amendments

- 2026-12-29 · [Exclude standalone process rules from the iOS runtime configuration](002-process-rules.md)
- 2026-12-29 · [What the Mihomo Tailscale importer can convert](003-mihomo-import.md)
