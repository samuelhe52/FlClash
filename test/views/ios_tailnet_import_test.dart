import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_profile.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/tailscale.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:prism_ui/prism_ui.dart';

import '../helpers/applied.dart';
import '../helpers/core_mocks.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

const _testKey = 'tskey-auth-not-a-credential';
const _prior = Tailscale(hostname: 'chosen');
const _ready = MeshStatus(
  state: MeshState.needsLogin,
  login: MeshLoginReady('https://login.invalid/'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final first = Profile.normal(label: 'subscription');
  final daily = Profile.normal(
    label: 'daily',
  ).copyWith(lastUpdateDate: DateTime.utc(2026, 3, 10));
  late ProviderContainer container;
  late StreamController<MeshStatus> stream;
  late List<MethodCall> calls;
  late ImportedTailnet node;
  late CoreMocks core;

  Future<void> pump(WidgetTester tester, {bool fail = false}) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final before = globalState.appliedConfig;
    addTearDown(() => globalState.appliedConfig = before);
    globalState.appliedConfig = const AppliedUnknown();
    stream = StreamController<MeshStatus>.broadcast();
    addTearDown(stream.close);
    calls = [];
    node = ImportedTailnet(
      const Tailscale(enable: true, acceptRoutes: true),
      _testKey,
    );
    const channel = MethodChannel('$packageName/ios_core');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (fail) throw PlatformException(code: 'stopped', message: _testKey);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    core = coreMocks();
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(() => TestProfiles([first, daily])),
        currentProfileIdProvider.overrideWithBuild((_, _) => first.id),
        tailnetDefaultHostnameProvider.overrideWith(
          (_) async => 'default-device',
        ),
        tailscaleSettingProvider.overrideWithBuild((_, _) => _prior),
        tailnetStatusProvider.overrideWith((_) => stream.stream),
        coreHandlerProvider.overrideWithValue(core.controller),
        initProvider.overrideWithBuild((_, _) => true),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.listen(currentProfileIdProvider, (_, _) {});
    container.listen(tailscaleSettingProvider, (_, _) {});
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container.read(viewSizeProvider.notifier).value = const Size(800, 1600);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          locale: Locale('en'),
          child: TailscaleView(isIOS: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void applied(Profile profile) {
    globalState.appliedConfig = AppliedRunning(appliedKey, (
      counts: noConfigCounts,
      inputs: (
        SetupState(
          profileId: profile.id,
          profileLastUpdateDate: profile.lastUpdateDate?.millisecondsSinceEpoch,
          profileType: profile.type,
          rules: const [],
          proxyGroups: const [],
          addedRules: const [],
          script: null,
          overrides: const ProfileOverrides(),
        ),
        container.read(configInputsProvider),
        const CoreOptions(testUrl: 'https://example.invalid'),
      ),
    ));
  }

  Future<void> answer(
    WidgetTester tester, {
    required bool approve,
    Profile? profile,
  }) async {
    final done = container
        .read(setupActionProvider.notifier)
        .reviewIosProfile(profile ?? daily, node, 19);
    await tester.pumpAndSettle();
    final l = currentAppLocalizations;
    expect(
      find.textContaining(l.iosProcessRules(19), findRichText: true),
      findsWidgets,
    );
    expect(find.textContaining(_testKey, findRichText: true), findsNothing);
    expect(find.textContaining('chosen', findRichText: true), findsWidgets);
    expect(calls, isEmpty);
    await tester.tap(
      find.text(approve ? l.enableTailscale : l.iosTailnetKeep).last,
    );
    await tester.pumpAndSettle();
    await done;
  }

  testWidgets(
    'iOS uses the VPN and allows an independent device name without storing a key',
    (tester) async {
      await pump(tester);
      final l = currentAppLocalizations;
      expect(find.text(l.meshTunOffNote), findsNothing);
      expect(find.text(l.iosTailnetLogin), findsOneWidget);
      expect(find.text(l.authKey), findsNothing);
      await tester.tap(find.text(l.deviceName));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'my-phone');
      await tester.tap(find.byType(TextButton).last);
      await tester.pumpAndSettle();
      expect(container.read(tailscaleSettingProvider).hostname, 'my-phone');
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'declining the imported login leaves the selected profile and settings untouched',
    (tester) async {
      await pump(tester);
      await answer(tester, approve: false);
      expect(container.read(currentProfileIdProvider), first.id);
      expect(container.read(tailscaleSettingProvider), _prior);
      expect(node.hasKey, isFalse);
      stream.add(_ready);
      await tester.pump();
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'waits for the approved revision and a settled login request, sends once',
    (tester) async {
      await pump(tester);
      await answer(tester, approve: true);
      final settings = container.read(tailscaleSettingProvider);
      expect(
        settings,
        const Tailscale(enable: true, hostname: 'chosen', acceptRoutes: true),
      );
      expect(jsonEncode(settings.toJson()), isNot(contains(_testKey)));
      expect(container.read(currentProfileIdProvider), daily.id);
      when(() => core.api.wakeTailnet()).thenAnswer((_) async {});
      applied(first);
      stream.add(const MeshStatus(state: MeshState.onDemand));
      stream.add(_ready);
      await tester.pump();
      applied(
        daily.copyWith(lastUpdateDate: DateTime.utc(2026, 3, 10, 0, 0, 0, 456)),
      );
      stream.add(_ready);
      await tester.pump();
      expect(calls, isEmpty);
      verifyNever(() => core.api.wakeTailnet());
      applied(daily);
      stream.add(const MeshStatus(state: MeshState.onDemand));
      await tester.pump();
      verify(() => core.api.wakeTailnet()).called(1);
      expect(calls, isEmpty);
      stream.add(
        const MeshStatus(
          state: MeshState.needsLogin,
          login: MeshLoginFetching(),
        ),
      );
      await tester.pump();
      expect(calls, isEmpty);
      stream.add(_ready);
      await tester.pump();
      stream.add(
        const MeshStatus(
          state: MeshState.needsLogin,
          login: MeshLoginFailed('refused'),
        ),
      );
      await tester.pump();
      expect(calls.single.method, 'loginTailnet');
      expect(calls.single.arguments, {
        'hostname': 'chosen',
        'controlURL': '',
        'authKey': _testKey,
      });
      expect(node.hasKey, isFalse);
    },
  );

  testWidgets(
    'leaving the profile discards the credential even if switched right back',
    (tester) async {
      await pump(tester);
      await answer(tester, approve: true);
      final selected = container.read(currentProfileIdProvider.notifier);
      selected.value = first.id;
      selected.value = daily.id;
      applied(daily);
      stream.add(_ready);
      await tester.pump();
      expect(node.hasKey, isFalse);
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'custom template sign-in waits for the editor’s final stamp and cannot use an older revision',
    (tester) async {
      await pump(tester);
      final custom = daily.copyWith(type: ProfileType.custom);
      container.read(profilesProvider.notifier).put(custom);
      await answer(tester, approve: true, profile: custom);
      container.read(profilesActionProvider.notifier).touchProfile(custom.id);
      await tester.pump();
      applied(custom);
      stream.add(_ready);
      await tester.pump();
      expect(calls, isEmpty);
      applied(container.read(profileProvider(custom.id))!);
      stream.add(
        const MeshStatus(
          state: MeshState.needsLogin,
          login: MeshLoginFailed('expired'),
        ),
      );
      await tester.pump();
      expect(calls.single.method, 'loginTailnet');
      expect(node.hasKey, isFalse);
    },
  );

  testWidgets(
    'running is never signed out and a later manual logout cannot reuse the import',
    (tester) async {
      await pump(tester);
      await answer(tester, approve: true);
      applied(daily);
      stream.add(const MeshStatus(state: MeshState.running));
      await tester.pump();
      stream.add(_ready);
      await tester.pump();
      expect(node.hasKey, isFalse);
      expect(calls, isEmpty);
    },
  );

  testWidgets('a change of control server discards the one-use credential', (
    tester,
  ) async {
    await pump(tester);
    await answer(tester, approve: true);
    applied(daily);
    final setting = container.read(tailscaleSettingProvider.notifier);
    setting.value = container
        .read(tailscaleSettingProvider)
        .copyWith(controlUrl: 'https://other.invalid/');
    stream.add(_ready);
    await tester.pump();
    expect(node.hasKey, isFalse);
    expect(calls, isEmpty);
  });

  testWidgets(
    'an unavailable extension cannot leak its error or retry the key',
    (tester) async {
      await pump(tester, fail: true);
      await answer(tester, approve: true);
      applied(daily);
      stream.add(_ready);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining(_testKey, findRichText: true), findsNothing);
      expect(node.hasKey, isFalse);
      expect(calls, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );
}
