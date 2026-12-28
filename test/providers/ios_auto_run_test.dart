import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/dashboard/widgets/current_outbound_toggle.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:prism_ui/banner.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_app.dart';

class _MockIosCore extends Mock implements IosCore {}

class _Usage extends UsageAction {
  int snapshots = 0;

  @override
  Future<void> collectLast() async => snapshots++;
}

class _Setup extends SetupAction {
  @override
  Future<bool> applyProfile({bool silence = false, bool force = false}) async =>
      true;

  @override
  Future<bool> inputsApplied() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late SetupAction action;
  late _MockIosCore ios;
  late ValueNotifier<RunningTunnel?> observed;
  late MockCoreApi api;
  late bool developer;
  late Future<String> Function() options;
  late _Usage usage;
  final started = (
    since: DateTime.fromMillisecondsSinceEpoch(1000),
    options: '{}',
  );

  void apply({int? profileId, bool mesh = false}) {
    container.read(currentProfileIdProvider.notifier).value = profileId;
    container.read(tailscaleSettingProvider.notifier).value = Tailscale(
      enable: mesh,
    );
    final options = container.read(coreOptionsProvider);
    final state = SetupState(
      profileId: profileId,
      profileLastUpdateDate: null,
      profileType: ProfileType.file,
      rules: const [],
      proxyGroups: const [],
      addedRules: const [],
      script: null,
      overrides: const ProfileOverrides(),
    );
    globalState.appliedConfig = AppliedRunning(
      (
        digest: 'accepted',
        recipe: const Recipe(source: 'active.yaml'),
        tailscaleInbound: const TailscaleInbound(),
        host: const {},
        options: options,
      ),
      (
        counts: noConfigCounts,
        inputs: (state, container.read(configInputsProvider), options),
      ),
    );
  }

  setUp(() {
    final previous = globalState.appliedConfig;
    addTearDown(() => globalState.appliedConfig = previous);
    developer = false;
    usage = _Usage();
    options = () async => '{}';
    ios = _MockIosCore();
    api = MockCoreApi();
    observed = ValueNotifier(null);
    when(() => ios.running).thenReturn(observed);
    when(() => ios.onTunnel).thenAnswer((_) => observed.value != null);
    when(() => ios.api).thenReturn(api);
    when(() => ios.changes).thenAnswer((_) => const Stream.empty());
    when(ios.refresh).thenAnswer((_) async => null);
    when(ios.checkVpnAvailability).thenAnswer((_) async {});
    when(() => ios.publish(any(), any())).thenAnswer((_) async {});
    when(() => ios.startTunnel(any())).thenAnswer((_) async {
      observed.value = started;
      return null;
    });
    when(ios.stopTunnel).thenAnswer((_) async {
      observed.value = null;
    });
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        coreHandlerProvider.overrideWithValue(CoreController.scoped(ios)),
        iosCoreProvider.overrideWithValue(ios),
        isDeveloperBuildProvider.overrideWith((_) => developer),
        iosTunnelOptionsProvider.overrideWith((_) => options()),
        usageActionProvider.overrideWith(() => usage),
        setupActionProvider.overrideWith(_Setup.new),
        coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
        screensSeenProvider.overrideWithBuild((_, _) => false),
      ],
    );
    container.listen(currentProfileIdProvider, (_, _) {});
    container.listen(tailscaleSettingProvider, (_, _) {});
    action = container.read(setupActionProvider.notifier);
    container
        .read(appSettingProvider.notifier)
        .update((s) => s.copyWith(autoRun: true));
  });

  tearDown(() {
    container.dispose();
    observed.dispose();
  });

  testWidgets(
    'Developer Start reports Simulator VPN unavailability on the dashboard',
    (tester) async {
      developer = true;
      container.read(initProvider.notifier).value = true;
      globalState.container = container;
      const channel = MethodChannel('test/ios_start');
      final tunnel = IosTunnel(channel);
      addTearDown(tunnel.close);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'checkVpnAvailability');
        throw PlatformException(code: 'vpn_unavailable');
      });
      when(
        ios.checkVpnAvailability,
      ).thenAnswer((_) => tunnel.checkVpnAvailability());
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: HostApp(
            navigatorKey: globalState.navigatorKey,
            builder: (_, child) =>
                BannerHost(stacked: false, topInset: 0, child: child!),
            home: const Center(
              child: OutboundStartToggle(
                size: 60,
                running: false,
                suspended: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(OutboundStartToggle));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.text(currentAppLocalizations.iosSimulatorVpnUnavailable),
        findsOneWidget,
      );
      verifyNever(() => ios.startTunnel(any()));
      verifyNever(api.startEngine);
      expect(container.read(runTimeProvider), isNull);
    },
  );

  test(
    'Developer cannot publish a VPN plan or start on a supported device',
    () async {
      developer = true;
      apply(profileId: 1);
      await action.publishTunnelOptions();
      expect(await action.setRunning(true), isFalse);
      verifyNever(() => ios.publish(any(), any()));
      verifyNever(() => ios.startTunnel(any()));
      verifyNever(api.startEngine);
    },
  );

  test('a restored auto-run preference never starts a stopped VPN', () async {
    await action.initStatus();
    expect(container.read(runTimeProvider), isNull);
    verifyNever(() => ios.startTunnel(any()));
    verifyNever(api.startEngine);
  });

  test('adopts an external run, then respects a manual system stop', () async {
    observed.value = started;
    await action.initStatus();
    expect(container.read(runTimeProvider), isNotNull);
    observed.value = null;
    await action.refreshTunnel();
    expect(container.read(runTimeProvider), isNull);
    verifyNever(() => ios.startTunnel(any()));
    verifyNever(ios.stopTunnel);
    verifyNever(api.stopEngine);
  });

  test(
    'an unavailable VPN rejects even before preparing the profile',
    () async {
      when(
        ios.checkVpnAvailability,
      ).thenThrow(const MessageException('Simulator'));
      await expectLater(
        action.setRunning(true),
        throwsA(isA<MessageException>()),
      );
      verifyNever(ios.refresh);
      verifyNever(() => ios.startTunnel(any()));
      expect(container.read(iosTunnelIntentProvider), isNull);
    },
  );

  test(
    'a cleared profile revokes external start and cannot request a VPN',
    () async {
      apply();
      await expectLater(
        action.setRunning(true),
        throwsA(isA<MessageException>()),
      );
      verify(() => ios.publish(null, null)).called(1);
      verifyNever(() => ios.startTunnel(any()));
    },
  );

  test(
    'a direct Tailscale-only plan is valid, but a fallback revokes it',
    () async {
      apply(mesh: true);
      expect(await action.setRunning(true), isTrue);
      verifyInOrder([
        () => ios.publish('accepted', '{}'),
        () => ios.startTunnel('{}'),
      ]);
      globalState.appliedConfig = const AppliedFallback();
      await action.publishTunnelOptions();
      verify(() => ios.publish(null, null)).called(1);
      verifyNever(api.startEngine);
    },
  );

  test('pending mesh preferences cannot overwrite the accepted plan', () async {
    apply(profileId: 1, mesh: true);
    container.read(tailscaleSettingProvider.notifier).value = const Tailscale();
    await action.publishTunnelOptions();
    verifyNever(() => ios.publish(any(), any()));
  });

  test(
    'a settled tunnel takes its last usage sample before stopping',
    () async {
      observed.value = started;
      await action.initStatus();
      when(ios.stopTunnel).thenAnswer((_) async {
        expect(usage.snapshots, 1);
        observed.value = null;
      });
      expect(await action.setRunning(false), isTrue);
      verify(ios.stopTunnel).called(1);
      expect(container.read(runTimeProvider), isNull);
    },
  );

  test(
    'Stop reaches native during option preparation and supersedes its failure',
    () async {
      apply(profileId: 1);
      final entered = Completer<void>();
      final release = Completer<String>();
      options = () {
        entered.complete();
        return release.future;
      };
      final first = action.setRunning(true);
      await entered.future;
      final stop = action.setRunning(false);
      await pumpEventQueue();
      verify(ios.stopTunnel).called(1);
      release.completeError(const MessageException('old options'));
      expect(await first, isFalse);
      expect(await stop, isTrue);
      verifyNever(() => ios.startTunnel(any()));
      verifyNever(ios.stopTunnel);
    },
  );

  for (final restart in [false, true]) {
    test(
      'Stop interrupts the pending native Start (restart: $restart)',
      () async {
        apply(profileId: 1);
        final entered = Completer<void>();
        final release = Completer<void>();
        final acknowledged = Completer<void>();
        final commands = <String>[];
        when(() => ios.startTunnel(any())).thenAnswer((_) async {
          commands.add('start');
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
            throw const MessageException('superseded');
          }
          observed.value = started;
          return null;
        });
        when(ios.stopTunnel).thenAnswer((_) async {
          commands.add('stop');
          await acknowledged.future;
          if (restart) throw const MessageException('superseded stop');
          observed.value = null;
        });
        final first = action.setRunning(true);
        await entered.future;
        final stop = action.setRunning(false);
        final duplicated = action.setRunning(false);
        final last = restart ? action.setRunning(true) : null;
        await pumpEventQueue();
        final preempted = commands.contains('stop');
        release.complete();
        await pumpEventQueue();
        expect(commands, ['start', 'stop']);
        acknowledged.complete();
        final results = await Future.wait([first, stop, duplicated, ?last]);
        expect(preempted, isTrue);
        expect(results, [false, !restart, !restart, if (restart) true]);
        expect(commands, ['start', 'stop', if (restart) 'start']);
        expect(container.read(iosTunnelIntentProvider), isNull);
        expect(container.read(isStartProvider), restart);
      },
    );
  }

  test('a newer stop cancels a pending start before dispatch', () async {
    final release = Completer<void>();
    final entered = Completer<void>();
    when(ios.refresh).thenAnswer((_) async {
      if (!entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      return null;
    });
    final start = action.setRunning(true);
    await entered.future;
    final stop = action.setRunning(false);
    await pumpEventQueue();
    final stoppedBeforeStatus = verify(ios.stopTunnel).callCount;
    release.complete();
    expect(await start, isFalse);
    expect(await stop, isTrue);
    expect(stoppedBeforeStatus, 1);
    verifyNever(ios.stopTunnel);
    verifyNever(() => ios.startTunnel(any()));
    expect(container.read(iosTunnelIntentProvider), isNull);
    expect(container.read(runTimeProvider), isNull);
  });

  test(
    'failed permission clears the pending animation without a run',
    () async {
      apply(profileId: 1);
      when(
        () => ios.startTunnel(any()),
      ).thenThrow(const MessageException('denied'));
      await expectLater(
        action.setRunning(true),
        throwsA(isA<MessageException>()),
      );
      expect(container.read(iosTunnelIntentProvider), isNull);
      verify(() => ios.startTunnel('{}')).called(1);
      expect(container.read(runTimeProvider), isNull);
      verifyNever(api.startEngine);
    },
  );
}
