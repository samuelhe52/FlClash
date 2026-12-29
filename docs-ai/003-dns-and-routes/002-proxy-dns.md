# 003.002 — Resolve a proxy through the profile’s own DNS on iOS

Implementation choice. The fix needs no change to Concord, which can already resolve the affected proxies with the profile’s ordinary DNS group.

This fork removes the [DNS listener](000-plan.md#the-dns-listener) on iOS because a suspended app can hold the port when Control Center starts the extension. The original recipe left a proxy resolver pointing at that closed port. Restoring the listener would bring the port conflict back, including for a VPN started in the app, because the extension starts before the app’s Core goes idle. Giving the extension sole ownership would still leave proxy tests in the app without a resolver while the VPN is off.

## Decision

`setup_profile.dart` asks `iosProxyDnsPatch` (`lib/common/ios_profile.dart`) whether the profile’s only proxy resolver is its own listener. It recognizes plain UDP to `127.0.0.1`, with or without the `udp://` prefix, on the same port as a listener on `127.0.0.1` or `0.0.0.0`.

For this case FlClash sends an empty `proxy-server-nameserver` list. Concord `75f4014f` then resolves proxy hostnames through the profile’s ordinary DNS group, including its `nameserver-policy`. The [pass-through rule](../../.agents/rules.md#invalid-configuration) matters here. The endpoint was the profile’s own resolver, and FlClash itself removed its socket. Calling that resolver internally preserves the requested DNS service. The saved subscription stays unchanged.

The patch comes before the user’s DNS overrides, so an explicit proxy resolver wins. Mixed lists, routed endpoints and other ports keep their original meaning. Concord rejects an empty list beside `respect-rules` or a proxy policy, so FlClash leaves the profile alone when either is in effect after the user’s overrides.

The patch applies only while `proxy-server-nameserver` still holds the value FlClash read, because a subscription can refresh in between. An earlier draft compared the whole DNS section. That needed special handling for YAML anchors and values JSON cannot carry, and a change to the shared YAML reader. Comparing one key leaves a narrow gap: a refresh that changes only the listener’s port, the rule setting or the policy between the two reads goes unnoticed until the next apply.

## Evidence

- **Physical iPhone, manual override.** With the VPN active, all 14 nodes visible in both samples went from failure to a measured delay. The selected node returned 109 ms and carried traffic in both directions. The override remained enabled. Tools → DNS applies it to every URL and file profile.
- **Physical iPhone, automatic fix.** The maintainer tested a release build of `7ca19cb5` and confirmed that the fix works. The test plan was to remove the manual override, then check proxies with the VPN off, after a start in the app and after a start from Control Center. The result was reported as a whole, without separate results or measurements for each step.
- **macOS, stock Concord with the iOS host profile.** A second Core could not take the first Core’s DNS port after its engine stopped. With one listener in fake-IP mode, the proxy lookup returned a synthetic address unless the hostname was excluded. With no listener and an empty proxy list, the ordinary DNS server returned a real address. This leaves IPv4 loopback inside the extension untested.
- **macOS, FlClash recipe.** The regression in `test/common/ios_profile_test.dart` composes a self-referencing profile with stock Concord and gets an empty proxy resolver list. The cases above that must stay untouched keep theirs.

## Limits

A listener written as `:PORT` or `[::]:PORT` is not recognized. A profile that points at itself while `respect-rules` or a proxy policy is in effect still cannot resolve its proxies.
