# 003.003 — App settings own the iOS tunnel

The fork uses one set of [tunnel settings](../../README.md#ios-profiles) across profiles. This is an implementation choice, not an iOS restriction. Switching or refreshing a subscription cannot change the device's route exclusions through YAML `tun`. The trade-off is that importing a profile can succeed without applying an MTU or route the profile relies on.

`recipePatchOf` replaces `tun` with `enable: false` and `dns-hijack: [any:53]` for Concord. This disables creation of a second tunnel, not the VPN. The Network Extension supplies the existing tunnel to Concord. `iosTunnelOptionsProvider` publishes the app's MTU, congestion controller and routes in the [saved plan](../002-tunnel-lifecycle/000-plan.md), so a start from Control Center uses the same settings as a start in the app. Changes to these options take effect on restart.

`extensionMtu` treats the shared default of `9000` as `1500` on iOS. It cannot distinguish a typed `9000` from an unset value. Both the settings row and the tunnel use the converted value.
