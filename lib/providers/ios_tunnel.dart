import 'dart:isolate';

import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/core/ios/backend.dart';
import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:fl_clash/core/ios/tunnel_options.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'config.dart';
import 'core.dart';
import 'state.dart';

final iosTunnelOptionsProvider = FutureProvider<String>((ref) async {
  final (:mtu, :congestionController) = ref.watch(
    patchClashConfigProvider.select(
      (state) => (
        mtu: state.tun.mtu,
        congestionController: state.tun.congestionController,
      ),
    ),
  );
  final (:tailscale, :acceptRoutes) = ref.watch(
    tailscaleSettingProvider.select(
      (state) => (
        tailscale: state.enable,
        acceptRoutes: state.enable && state.acceptRoutes,
      ),
    ),
  );
  final routes = await ref.watch(vpnRouteAddressProvider.future);
  return Isolate.run(
    () => encodeTunnelOptions(
      mtu: mtu,
      congestionController: congestionController,
      routeAddress: routes,
      tailscale: tailscale,
      acceptRoutes: acceptRoutes,
    ),
  );
});

final iosTunnelProvider = Provider<IosTunnel?>((_) => iosTunnel);

final iosCoreProvider = Provider<IosCore?>(
  (ref) => system.isIOS ? ref.watch(coreHandlerProvider).iosCore : null,
);

final iosRunningTunnelProvider = Provider<RunningTunnel?>((ref) {
  final running = ref.watch(iosCoreProvider)?.running;
  if (running == null) return null;
  running.addListener(ref.invalidateSelf);
  ref.onDispose(() => running.removeListener(ref.invalidateSelf));
  return running.value;
});

final iosTunnelIntentProvider = NotifierProvider<IosTunnelIntent, bool?>(
  IosTunnelIntent.new,
);

class IosTunnelIntent extends Notifier<bool?> {
  @override
  bool? build() => null;

  void show(bool? value) => state = value;
}
