import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_profile.dart';
import 'package:fl_clash/database/backup.dart';
import 'package:fl_clash/database/database.dart' show ProfilesCompanionExt;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/app_paths.dart';
import '../helpers/database.dart';
import '../helpers/preferences.dart';
import '../helpers/test_profiles.dart';

const _source = '''
proxies:
  - {type: tailscale, name: Mesh, auth-key: tskey-auth-never-store, hostname: approved-host}
rules:
  - DOMAIN-SUFFIX,ts.net,Mesh
  - PROCESS-NAME,helper,DIRECT
  - MATCH,DIRECT
''';

class _Review extends SetupAction {
  final reviews = <({Profile profile, ImportedTailnet? node, int count})>[];

  @override
  Future<void> reviewIosProfile(
    Profile profile,
    ImportedTailnet? node,
    int processRules,
  ) async {
    reviews.add((profile: profile, node: node, count: processRules));
  }
}

class _Restore extends BackupAction {
  final warnings = <String>[];
  @override
  Future<void> showSkippedTailnet(String message) async =>
      warnings.add(message);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const selected = Profile(
    id: 4,
    label: 'Selected',
    autoUpdateDuration: Duration.zero,
  );
  const custom = Profile(
    id: 8,
    label: 'Mine',
    type: ProfileType.custom,
    autoUpdateDuration: Duration.zero,
  );
  late Directory dir;
  late ProviderContainer container;
  late _Review setup;
  late _Restore restore;
  setUpAll(() async {
    await mockPreferences({'version': 1});
    loadAppLocalizations(const Locale('en'));
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ios-template-');
    addTearDown(() => dir.deleteSync(recursive: true));
    await useAppPaths(dir);
    final db = useTestDatabase();
    await db.profilesDao.putAll([custom.toCompanion()]);
    setup = _Review();
    restore = _Restore();
    container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => selected.id),
        profilesProvider.overrideWith(() => TestProfiles([selected, custom])),
        setupActionProvider.overrideWith(() => setup),
        backupActionProvider.overrideWith(() => restore),
      ],
    );
    globalState.container = container;
    addTearDown(container.dispose);
    container
      ..listen(configProvider, (_, _) {})
      ..listen(customProxiesProvider, (_, _) {})
      ..listen(clashProvidersProvider, (_, _) {})
      ..listen(proxyGroupsProvider(custom.id), (_, _) {})
      ..listen(profileRulesProvider(custom.id), (_, _) {})
      ..listen(proxyDialersProvider(custom.id), (_, _) {});
    await pumpEventQueue();
  });

  test(
    'only accepting a custom replacement offers the extracted node and process warning for that custom profile',
    () async {
      final action = container.read(profilesActionProvider.notifier);
      for (final accepted in [false, true]) {
        final count = await action.importCustomSource(
          custom.id,
          utf8.encode(_source),
          isIOS: true,
          accept: () async {
            expect(setup.reviews, isEmpty);
            return accepted;
          },
        );
        if (!accepted) {
          expect(count, isNull);
          expect(setup.reviews, isEmpty);
        }
      }
      final review = setup.reviews.single;
      expect(review.profile.id, custom.id);
      expect(review.profile.lastUpdateDate, isNotNull);
      expect(review.count, 1);
      expect(review.node!.settings.hostname, 'approved-host');
      expect(review.node!.takeKey(), 'tskey-auth-never-store');
      expect(review.node!.takeKey(), isNull);
      expect(container.read(currentProfileIdProvider), selected.id);
      expect(container.read(customProxiesProvider).value, isEmpty);
      expect(
        jsonEncode(container.read(configProvider).toJson()),
        isNot(contains('tskey-')),
      );
    },
  );

  test('a template without a node still reports its process rules', () async {
    await container
        .read(profilesActionProvider.notifier)
        .importCustomSource(
          custom.id,
          utf8.encode('rules: ["PROCESS-NAME,helper,DIRECT", "MATCH,REJECT"]'),
          isIOS: true,
          accept: () async => true,
        );
    final review = setup.reviews.single;
    expect(review.node, isNull);
    expect(review.count, 1);
    expect(review.profile.id, custom.id);
  });

  test(
    'restoring a staged profile drops its key, preserves the app node and warns once',
    () async {
      const own = Tailscale(enable: true, hostname: 'my-device');
      container.read(tailscaleSettingProvider.notifier).value = own;
      final action = container.read(backupActionProvider.notifier);
      final staged = File(
        BackupEntries.resolve(
          '${dir.path}/stage',
          BackupEntries.profile(selected.id),
        ),
      );
      await staged.safeWriteAsString(_source);
      await action.applyRestore(
        const MigrationData(
          snapshot: DatabaseSnapshot(complete: true, profiles: [selected]),
        ),
        RestoreOption.onlyProfiles,
        stagingDirPath: '${dir.path}/stage',
        isIOS: true,
      );
      expect(
        restore.warnings.single,
        currentAppLocalizations.iosRestoreSkippedTailnet,
      );
      expect(
        await (await selected.file).readAsString(),
        isNot(contains('tskey-')),
      );
      expect(container.read(tailscaleSettingProvider), own);
      expect(setup.reviews, isEmpty);
    },
  );

  test(
    'a settings-only restore cannot activate a foreign identity and does not warn on an identical restore',
    () async {
      final action = container.read(backupActionProvider.notifier);
      final config = container.read(configProvider);
      Future<void> apply(Config source) => action.applyRestore(
        MigrationData(
          configMap:
              jsonDecode(jsonEncode(source.toJson())) as Map<String, Object?>,
        ),
        RestoreOption.all,
        isIOS: true,
      );
      await apply(config);
      expect(restore.warnings, isEmpty);
      await apply(
        config.copyWith(
          tailscale: const Tailscale(
            enable: true,
            hostname: 'foreign',
            authKey: 'tskey-auth-never-store',
          ),
        ),
      );
      expect(container.read(tailscaleSettingProvider), config.tailscale);
      expect(
        restore.warnings.single,
        currentAppLocalizations.iosRestoreSkippedTailnet,
      );
      expect(setup.reviews, isEmpty);
    },
  );
}
