import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_profile.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_mocks.dart';
import '../helpers/test_profiles.dart';

const _armor = '-----BEGIN AGE ENCRYPTED FILE-----\nsynthetic ciphertext';
const _credential = 'sensitive-import-value';
const _plain =
    '''
proxies:
 - {type: tailscale, name: Mesh, hostname: phone, auth-key: $_credential}
rules:
 - DOMAIN-SUFFIX,ts.net,Mesh
 - PROCESS-NAME,app,DIRECT
 - MATCH,REJECT
''';

class _IosProfiles extends ProfilesAction {
  @override
  bool get iosProfiles => true;
}

class _Consent extends SetupAction {
  final reviewed =
      <({Profile profile, String? host, int count, bool hasKey})>[];
  int applies = 0;

  @override
  Future<void> reviewIosProfile(
    Profile profile,
    ImportedTailnet? node,
    int processRules,
  ) async {
    reviewed.add((
      profile: profile,
      host: node?.settings.hostname,
      count: processRules,
      hasKey: node?.takeKey() == _credential,
    ));
  }

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) =>
      applies++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late CoreMocks core;
  late _Consent consent;
  late ProfilesAction action;
  late Profile remote;
  late File file;
  late String body;
  late String disposition;
  late HttpServer server;
  final checked = <String>[];

  setUpAll(() {
    loadAppLocalizations(const Locale('en'));
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '1.0',
      buildNumber: '1',
    );
  });

  setUp(() async {
    final home = await Directory.systemTemp.createTemp('ios-profile-refresh-');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    body = _armor;
    disposition = 'safe.yaml';
    server.listen((request) async {
      request.response.headers.set(
        'content-disposition',
        'attachment; filename="$disposition"',
      );
      request.response.write(body);
      await request.response.close();
    });
    remote = Profile.normal(
      url: 'http://127.0.0.1:${server.port}/subscription',
    ).copyWith(ageSecretKey: 'age-key');
    file = await remote.file;
    await file.safeWriteAsString('previous');
    checked.clear();
    consent = _Consent();
    core = coreMocks();
    when(() => core.api.decryptConfig(any(), 'age-key')).thenAnswer((
      invocation,
    ) async {
      expect(
        await File(
          invocation.positionalArguments.first as String,
        ).readAsString(),
        _armor,
      );
      return const TextOutput(text: _plain);
    });
    when(() => core.api.checkFile()).thenAnswer((invocation) async {
      final recipe = invocation.positionalArguments.single as Recipe;
      checked.add(await File(recipe.source).readAsString());
      return const ProfilePreview();
    });
    container = ProviderContainer(
      overrides: [
        profilesActionProvider.overrideWith(_IosProfiles.new),
        coreHandlerProvider.overrideWithValue(core.controller),
        profilesProvider.overrideWith(() => TestProfiles([remote])),
        currentProfileIdProvider.overrideWithBuild((_, _) => remote.id),
        setupActionProvider.overrideWith(() => consent),
      ],
    );
    globalState.container = container;
    addTearDown(container.dispose);
    container.listen(currentProfileIdProvider, (_, _) {});
    container.listen(tailscaleSettingProvider, (_, _) {});
    action = container.read(profilesActionProvider.notifier);
  });

  Profile saved() => container.read(profileProvider(remote.id))!;

  Future<void> rejected(Future<void> work) async {
    await expectLater(
      work,
      throwsA(
        isA<MessageException>().having(
          (e) => e.message,
          'message',
          isNot(contains(_credential)),
        ),
      ),
    );
    expect(await file.readAsString(), 'previous');
    expect(checked, isEmpty);
    expect(consent.reviewed, isEmpty);
    expect(consent.applies, 0);
    expect(saved(), remote);
  }

  test(
    'an encrypted local upload cannot use the extracted credential as its file label',
    () async {
      await rejected(
        action.saveContent(
          remote.copyWith(label: '$_credential.yaml'),
          utf8.encode(_armor),
        ),
      );
    },
  );

  test(
    'a credential disguised as the server filename invalidates even a silent refresh before validation',
    () async {
      disposition = '$_credential.yaml';
      await rejected(action.updateProfile(remote));
    },
  );

  test(
    'an edited URL containing the decrypted key never replaces the saved URL',
    () async {
      await rejected(
        action.saveProfile(remote.copyWith(url: '${remote.url}/$_credential')),
      );
    },
  );

  for (final edit in [false, true]) {
    test(
      'a user ${edit ? 'URL edit' : 'refresh'} reviews only the accepted, sanitized revision',
      () async {
        if (edit) {
          await action.saveProfile(remote.copyWith(url: '${remote.url}/new'));
          expect(saved().url, endsWith('/new'));
        } else {
          await action.updateProfile(remote, interactive: true);
        }
        expect(saved().lastUpdateDate, isNotNull);
        expect(saved().label, 'safe.yaml');
        expect(checked.single, isNot(contains(_credential)));
        expect(await file.readAsString(), checked.single);
        expect(consent.reviewed.single, (
          profile: saved(),
          host: 'phone',
          count: 1,
          hasKey: true,
        ));
        expect(consent.applies, 1);
      },
    );
  }

  test(
    'automatic, bulk and missing-file loads sanitize without consent or changing the app node',
    () async {
      const identity = Tailscale(enable: true, hostname: 'kept');
      container.read(tailscaleSettingProvider.notifier).value = identity;
      await action.updateProfile(remote);
      await action.updateProfiles();
      await file.delete();
      await action.restoreFile(saved());
      await file.delete();
      body = _plain;
      await action.updateProfile(saved(), ifMissing: true, interactive: true);
      expect(checked, hasLength(4));
      expect(checked, everyElement(isNot(contains(_credential))));
      expect(await file.readAsString(), isNot(contains(_credential)));
      expect(consent.reviewed, isEmpty);
      expect(container.read(tailscaleSettingProvider), identity);
    },
  );

  test(
    'a changed profile while decrypting does not install or review the superseded download',
    () async {
      final blocked = Completer<void>();
      final release = Completer<void>();
      when(() => core.api.decryptConfig(any(), 'age-key')).thenAnswer((
        _,
      ) async {
        blocked.complete();
        await release.future;
        return const TextOutput(text: _plain);
      });
      final work = action.updateProfile(remote, interactive: true);
      await Future.any([blocked.future, work]);
      expect(blocked.isCompleted, isTrue);
      final moved = remote.copyWith(url: '${remote.url}/moved');
      container.read(profilesProvider.notifier).put(moved);
      release.complete();
      await work;
      expect(saved(), moved);
      expect(await file.readAsString(), 'previous');
      expect(consent.reviewed, isEmpty);
      expect(consent.applies, 0);
    },
  );
}
