import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/ios/tunnel_options.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/banner.dart';

typedef _Target = ({DateTime since, String options});

final _restartTargetProvider = Provider.autoDispose<_Target?>((ref) {
  final running = ref.watch(iosRunningTunnelProvider);
  if (running == null ||
      ref.watch(iosTunnelIntentProvider) != null ||
      ref.watch(coreStatusProvider) != CoreStatus.connected) {
    return null;
  }
  final wanted = ref.watch(iosTunnelOptionsProvider).value;
  if (wanted == null || !needsTunnelRestart(running.options, wanted)) {
    return null;
  }
  return (since: running.since, options: wanted);
});

class IosTunnelManager extends ConsumerStatefulWidget {
  final Widget child;

  const IosTunnelManager({super.key, required this.child});

  @override
  ConsumerState<IosTunnelManager> createState() => _IosTunnelManagerState();
}

class _IosTunnelManagerState extends ConsumerState<IosTunnelManager> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    ref.listenManual(_restartTargetProvider, (previous, next) {
      if (next == null || next == previous) return;
      dialogs.showBanner(
        currentAppLocalizations.vpnConfigChangeDetected,
        level: BannerLevel.warning,
        onTap: () {
          if (!mounted || ref.read(_restartTargetProvider) != next) return;
          unawaited(globalState.safeRun(() => _restart(next)));
        },
      );
    });
    ref.listenManual(iosTunnelOptionsProvider, (previous, next) {
      if (previous?.value == null ||
          next.value == null ||
          previous?.value == next.value) {
        return;
      }
      unawaited(
        globalState.safeRun(
          ref.read(setupActionProvider.notifier).publishTunnelOptions,
        ),
      );
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _onLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (ref.read(initProvider)) {
        unawaited(
          globalState.safeRun(
            () => ref.read(setupActionProvider.notifier).refreshTunnel(),
          ),
        );
      }
    } else if (debouncer.flushAll()) {
      unawaited(globalState.safeRun(_keepAwake));
    }
  }

  Future<void> _keepAwake() async => ref.read(iosTunnelProvider)?.keepAwake();

  Future<void> _restart(_Target target) async {
    final action = ref.read(setupActionProvider.notifier);
    await action.refreshTunnel();
    if (!mounted || ref.read(_restartTargetProvider) != target) return;
    if (await action.setRunning(false) &&
        mounted &&
        ref.read(iosTunnelOptionsProvider).value == target.options) {
      await action.setRunning(true);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
