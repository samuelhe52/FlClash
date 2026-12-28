import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/ios_tunnel_manager.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/banner.dart';

import '../helpers/test_app.dart';

class _Setup extends SetupAction {
  final runs = <bool>[];
  int refreshes = 0;
  bool stopSucceeds = true;
  int publications = 0;

  @override
  Future<bool> setRunning(bool running, {bool initialize = false}) async {
    runs.add(running);
    return running || stopSucceeds;
  }

  @override
  Future<void> publishTunnelOptions() async => publications++;

  @override
  Future<void> refreshTunnel({String? error}) async => refreshes++;
}

void main() {
  const channel = MethodChannel('test/ios_manager');
  late IosTunnel tunnel;
  late List<String> asked;
  late ProviderContainer container;
  late _Setup action;
  late DateTime since;
  late String wanted;
  const original = '{"mtu":1500}';

  setUp(() {
    since = DateTime.fromMillisecondsSinceEpoch(1000);
    wanted = original;
    action = _Setup();
    asked = [];
    tunnel = IosTunnel(channel);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          asked.add(call.method);
          return null;
        });
    container = ProviderContainer(
      overrides: [
        setupActionProvider.overrideWith(() => action),
        iosRunningTunnelProvider.overrideWith(
          (_) => (since: since, options: original),
        ),
        iosTunnelOptionsProvider.overrideWith((_) async => wanted),
        iosTunnelProvider.overrideWithValue(tunnel),
        coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
      ],
    );
    container.read(initProvider.notifier).value = true;
    globalState.container = container;
  });

  tearDown(() async {
    container.dispose();
    await tunnel.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> pumpManager(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: HostApp(
          navigatorKey: globalState.navigatorKey,
          builder: (_, child) => BannerHost(
            stacked: false,
            topInset: 0,
            child: IosTunnelManager(child: child!),
          ),
          home: const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder tip() => find.text(currentAppLocalizations.vpnConfigChangeDetected);

  Future<void> change(WidgetTester tester, String options) async {
    wanted = options;
    container.invalidate(iosTunnelOptionsProvider);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets(
    'flushes pending edits before suspension and rereads status on resume',
    (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      await pumpManager(tester);
      var applied = 0;
      debouncer.call(
        FunctionTag.applyProfile,
        () => applied++,
        duration: const Duration(seconds: 2),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(applied, 1);
      expect(asked, ['keepAwake']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 3));
      expect(applied, 1);
      expect(action.refreshes, 1);
      expect(action.runs, isEmpty);
    },
  );

  testWidgets('only a tap restarts the current run with changed settings', (
    tester,
  ) async {
    await pumpManager(tester);
    await change(tester, '{"mtu":1400}');
    expect(tip(), findsOneWidget);
    expect(action.runs, isEmpty);
    expect(action.publications, 1);
    await tester.tap(tip());
    await tester.pumpAndSettle();
    expect(action.runs, [false, true]);
  });

  testWidgets('a superseded stop does not start the VPN again', (tester) async {
    await pumpManager(tester);
    await change(tester, '{"mtu":1400}');
    action.stopSucceeds = false;
    await tester.tap(tip());
    await tester.pumpAndSettle();
    expect(action.runs, [false]);
  });

  testWidgets('reverting an edit invalidates an outstanding banner', (
    tester,
  ) async {
    await pumpManager(tester);
    await change(tester, '{"mtu":1400}');
    await change(tester, original);
    await tester.tap(tip());
    await tester.pumpAndSettle();
    expect(action.runs, isEmpty);
  });
}
