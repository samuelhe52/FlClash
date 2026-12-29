import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_profile.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:native/native.dart' show RustLib;
import 'package:yaml/yaml.dart';

import '../test/helpers/app_paths.dart';

String _subscription(int generation) {
  final source = StringBuffer('''
mode: rule
dns:
  enable: true
  enhanced-mode: fake-ip
  listen: 127.0.0.1:1053
  nameserver: [system://]
  fake-ip-filter: ['+.local']
hosts:
''');
  for (var i = 0; i < 30; i++) {
    source.writeln('  asset$i.example: 192.0.2.${i + 1}');
  }
  source.writeln('proxies:');
  for (var i = 0; i < 84; i++) {
    source.writeln(
      '  - {name: node$i, type: ss, server: 192.0.2.${i + 1}, port: 443, '
      'cipher: aes-128-gcm, password: sample, udp: true, plugin: obfs, '
      'plugin-opts: {mode: http, host: test.example}}',
    );
  }
  source.writeln('proxy-groups:');
  for (var i = 0; i < 14; i++) {
    source.writeln(
      '  - {name: group$i, type: select, proxies: [node$i, node${i + 1}]}',
    );
  }
  source.writeln('rules:');
  if (generation > 0) source.writeln('  - UID,1000,REJECT');
  for (var i = 0; i < 19; i++) {
    source.writeln('  - PROCESS-NAME,app$i.exe,group${i % 4}');
  }
  for (var i = 0; i < 4090; i++) {
    source.writeln('  - DOMAIN,revision$generation-$i.example,group${i % 14}');
  }
  source.writeln('  - MATCH,DIRECT');
  return source.toString();
}

Future<Recipe> _recipe(Profile profile, {required bool enabled}) async {
  final source = await sourceRecipeOf(
    profileId: profile.id,
    type: profile.type,
    trustInbounds: false,
    scriptId: null,
  );
  return source.withPatch([
    ...await iosSourcePatch(source.source, const ProfileOverrides()),
    ...recipePatchOf(
      PatchInputs(
        patchConfig: defaultClashConfig,
        appendSystemDns: false,
        defaultUA: 'FlClash',
        tailscale: Tailscale(
          enable: enabled,
          hostname: 'simulator-test',
          acceptRoutes: true,
        ),
      ),
    ),
  ], hostEffects: false);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Concord refreshes a subscription and replays it offline', (
    tester,
  ) async {
    await expectLater(
      iosTunnel!.checkVpnAvailability(),
      throwsA(
        isA<MessageException>().having(
          (error) => error.message,
          'reason',
          currentAppLocalizations.iosSimulatorVpnUnavailable,
        ),
      ),
    );
    await RustLib.init();
    final home = await Directory.systemTemp.createTemp('profile-test-');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    final controller = CoreController();
    addTearDown(controller.close);
    await controller.start();
    await controller.init(0);
    final api = controller.api as RpcCoreApi;
    expect((await api.client.ready()).os, 'ios');
    expect((await api.capabilities()).features.mitm, isFalse);
    final yaml = _subscription(0)
        .replaceFirst(
          "'+.local'",
          "'+.local', '+.tailscale.com', '+.tailscale.io'",
        )
        .replaceFirst('proxy-groups:', '''
  - {name: Tailscale, type: tailscale, auth-key: tskey-test-once, udp: true,
     state-dir: /tmp/foreign, ephemeral: false, hostname: my-iphone, accept-routes: true}
proxy-groups:''')
        .replaceFirst('rules:', '''
rules:
  - DOMAIN-SUFFIX,ts.net,Tailscale
  - IP-CIDR,100.64.0.0/10,Tailscale,no-resolve
  - IP-CIDR6,fd7a:115c:a1e0::/48,Tailscale,no-resolve''');
    final parsed = await prepareIosProfile(utf8.encode(yaml));
    expect(parsed.processRules, 19);
    final node = parsed.node!;
    expect(node.settings.hostname, 'my-iphone');
    expect(node.settings.acceptRoutes, isTrue);
    expect(node.settings.authKey, isEmpty);
    expect(node.takeKey(), 'tskey-test-once');
    expect(node.takeKey(), isNull);
    final sanitized = utf8.decode(parsed.bytes);
    expect(sanitized, isNot(contains('tskey-')));
    expect(sanitized, isNot(contains('foreign')));
    final local = Profile.normal();
    final file = await local.file;
    await file.parent.create(recursive: true);
    await file.writeAsBytes(parsed.bytes);
    final imported = await api.previewProfile(
      await _recipe(local, enabled: true),
      document: true,
    );
    expect(imported.proxies, hasLength(84));
    expect(imported.rules, 4094);
    expect(sanitized, contains('PROCESS-NAME,app0.exe,group0'));
    expect(imported.document, isNot(contains('PROCESS-NAME,')));
    expect(imported.document, isNot(contains('tskey-')));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var generation = 0;
    server.listen((request) async {
      request.response.add(utf8.encode(_subscription(++generation)));
      await request.response.close();
    });
    var profile = Profile.normal(url: 'http://127.0.0.1:${server.port}/daily');
    final revisions = <String?>{};
    for (var round = 1; round <= 3; round++) {
      profile = round == 1
          ? await profile.update(validate: controller.validateProfile)
          : (await profile.refresh(
              validate: controller.validateProfile,
              accept: () => true,
            ))!;
      expect(
        await (await profile.file).readAsString(),
        contains('UID,1000,REJECT'),
      );
      final recipe = await _recipe(profile, enabled: true);
      final preview = await api.previewProfile(recipe, document: true);
      expect(preview.proxies, hasLength(84));
      expect(preview.proxyGroups, hasLength(14));
      expect(preview.rules, 4094);
      final document = loadYaml(preview.document!) as YamlMap;
      expect(document['dns'], isNot(contains('listen')));
      final rules = (document['rules'] as YamlList).cast<String>();
      expect(rules.take(3), [
        'DOMAIN-SUFFIX,ts.net,TAILSCALE',
        'IP-CIDR,100.64.0.0/10,TAILSCALE,no-resolve',
        'IP-CIDR6,fd7a:115c:a1e0::/48,TAILSCALE,no-resolve',
      ]);
      expect(rules[3], 'DOMAIN,revision$round-0.example,group0');
      expect(rules.last, 'MATCH,DIRECT');
      expect(
        document['dns']['fake-ip-filter'],
        containsAll(['+.local', '+.tailscale.com', '+.tailscale.io']),
      );
      final apply = await api.applyConfig(
        profile: ComposeProfile(recipe),
        selection: round == 1 ? const {} : (await api.general()).selections,
        options: const CoreOptionsArg(testUrl: ''),
        host: const HostSettings(
          externalController: '',
          secret: '',
          externalControllerCors: ControllerCorsArg(
            allowOrigins: [],
            allowPrivateNetwork: false,
          ),
          hostCredential: '',
        ),
        tailscaleInbound: const {},
      );
      expect(apply.digest, isNotNull);
      expect(apply.digest, preview.digest);
      expect((await api.getRules()).processRules, 0);
      revisions.add(apply.digest);
      if (round == 1) {
        expect((await api.selectProxy('group0', 'node1')).changed, isTrue);
      }
      expect((await api.general()).selections['group0'], 'node1');
    }
    expect(revisions, hasLength(3));
    final disabled = await api.previewProfile(
      await _recipe(profile, enabled: false),
      document: true,
    );
    final off = (loadYaml(disabled.document!) as YamlMap)['rules'] as YamlList;
    expect(off.take(3), [
      'DOMAIN-SUFFIX,ts.net,REJECT',
      'IP-CIDR,100.64.0.0/10,REJECT,no-resolve',
      'IP-CIDR6,fd7a:115c:a1e0::/48,REJECT,no-resolve',
    ]);
    await (await profile.file).delete();
    await controller.restart();
    await api.client.call(
      'config.apply',
      params: const {
        'source': {'replay': <String, Object?>{}},
      },
      decode: (result) => ConfigApplyResult.fromJson(result as JsonMap),
    );
    final restored = await api.general();
    expect(restored.fellBack, isFalse);
    expect((await api.getRules()).processRules, 0);
    expect(restored.selections['group0'], 'node1');
    expect(generation, 3);
    expect(await iosTunnel!.isRunning(), isFalse);
    expect((await api.engineStatus()).state, EngineState.configured);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
