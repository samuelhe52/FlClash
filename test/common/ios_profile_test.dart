import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_profile.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_compose.dart';

const _key = 'tskey-auth-synthetic-only';
const _daily =
    '''
mode: rule
proxies:
  - name: West
    type: ss
    server: edge.invalid
    port: 8388
    cipher: aes-128-gcm
    password: "test password"
    plugin: obfs
    plugin-opts: {mode: http, host: static.invalid}
  - name: Tailscale
    type: tailscale
    auth-key: &key '$_key' # $_key
    state-dir: /not-the-app-home
    ephemeral: false
    udp: true
    accept-routes: true
proxy-groups:
  - {name: Default, type: select, proxies: [West, DIRECT]}
hosts:
  printer.lan: 192.168.1.13
dns:
  enable: true
  listen: 127.0.0.1:1053
  listen-routing-mark: 12
  enhanced-mode: fake-ip
  fake-ip-filter: ["+.lan", "+.tailscale.com", "+.tailscale.io", "+.tailscale.io"]
  nameserver: [1.1.1.1]
rules:
  - DOMAIN-SUFFIX,ts.net,Tailscale
  - IP-CIDR,100.64.0.0/10,Tailscale,no-resolve
  - IP-CIDR6,fd7a:115c:a1e0::/48,Tailscale,no-resolve
  - PROCESS-NAME,helper.exe,DIRECT
  - PROCESS-PATH-WILDCARD,/opt/bin/*,REJECT
  - DOMAIN-SUFFIX,example.org,Default
  - MATCH,DIRECT
''';

Future<IosProfile> _parse(String input) =>
    prepareIosProfile(utf8.encode(input));

List<PatchEntry> _patch(Tailscale settings) => recipePatchOf(
  PatchInputs(
    patchConfig: const PatchClashConfig(
      redirPort: 9080,
      tproxyPort: 9081,
      interfaceName: 'eth0',
      interfaceNameMode: InterfaceNameMode.custom,
      routingMark: 5,
      mitm: Mitm(enable: true, hostname: ['test.invalid']),
    ),
    appendSystemDns: false,
    defaultUA: 'test',
    os: 'ios',
    addedRules: const [
      Rule(content: 'one.invalid', ruleTarget: 'DIRECT'),
      Rule(ruleAction: RuleAction.UID, content: '1000', ruleTarget: 'DIRECT'),
      Rule(
        ruleAction: RuleAction.PROCESS_NAME,
        content: 'app',
        ruleTarget: 'TAILSCALE',
      ),
      Rule(content: 'two.invalid', ruleTarget: 'TAILSCALE'),
    ],
    tailscale: settings,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'file validation, the exported source and profile JSON never see the key',
    () async {
      final dir = await Directory.systemTemp.createTemp('ios-profile');
      addTearDown(() => dir.deleteSync(recursive: true));
      await useAppPaths(dir);
      late ImportedTailnet node;
      final saved = await Profile.normal(label: 'daily').saveFile(
        utf8.encode(_daily),
        validate: (path, _) async {
          expect(await File(path).readAsString(), isNot(contains(_key)));
          return null;
        },
        review: (imported, processRules) {
          node = imported!;
          expect(processRules, 2);
        },
      );
      final source = await (await saved.file).readAsString();
      expect(
        '$source${jsonEncode(saved.toJson())}${node.settings}$node',
        isNot(contains(_key)),
      );
      expect(source, isNot(contains('state-dir')));
      final data = loadPlainYaml(source) as Map;
      expect((data['proxies'] as List).single['plugin-opts']['mode'], 'http');
      expect(data['proxy-groups'][0]['proxies'], ['West', 'DIRECT']);
      expect(data['hosts'], {'printer.lan': '192.168.1.13'});
      expect(data['dns']['fake-ip-filter'], ['+.lan']);
      expect(data['rules'], [
        'PROCESS-NAME,helper.exe,DIRECT',
        'PROCESS-PATH-WILDCARD,/opt/bin/*,REJECT',
        'DOMAIN-SUFFIX,example.org,Default',
        'MATCH,DIRECT',
      ]);
      expect(node.settings, const Tailscale(enable: true, acceptRoutes: true));
      expect(node.takeKey(), _key);
      expect(node.takeKey(), isNull);
      final renewed = await _parse(source);
      expect(renewed.node, isNull);
      expect(utf8.decode(renewed.bytes), source);
    },
  );

  test(
    'unsafe references and malformed credentials never reach validation or replace the file',
    () async {
      final dir = await Directory.systemTemp.createTemp('ios-rejection');
      addTearDown(() => dir.deleteSync(recursive: true));
      await useAppPaths(dir);
      final profile = Profile.normal(label: 'test');
      await profile.saveFile(
        utf8.encode('proxies: []'),
        validate: (_, _) async => null,
      );
      for (final document in [
        _daily.replaceFirst('[West, DIRECT]', '[West, Tailscale]'),
        _daily.replaceFirst('MATCH,DIRECT', 'MATCH,Tailscale'),
        _daily.replaceFirst('1.1.1.1', '1.1.1.1#Tailscale'),
        _daily.replaceFirst('type: ss', 'type: tailscale'),
        _daily.replaceFirst('udp: true', 'udp: false'),
        _daily.replaceFirst('ephemeral: false', 'ephemeral: true'),
        _daily.replaceFirst('udp: true', 'hostname: "bad\\0name"'),
        _daily.replaceFirst(
          'udp: true',
          'control-url: https://user:pass@bad.invalid',
        ),
        _daily.replaceFirst('udp: true', 'control-url: http://bad.invalid'),
        _daily.replaceFirst('udp: true', 'hostname: *key'),
        'extra: {auth_key: unsafe-value}',
        'extra: {auth-key: unsafe-value}',
        '${_daily}reuse: *key',
        '${_daily}broken: [$_key',
        '$_daily---\nsecond: $_key',
      ]) {
        await expectLater(
          profile.saveFile(
            utf8.encode(document),
            review: (_, _) => fail('invalid settings offered for approval'),
            validate: (_, _) async => fail('unsafe profile reached Core'),
          ),
          throwsA(
            isA<MessageException>().having(
              (e) => e.message,
              'message',
              isNot(contains(_key)),
            ),
          ),
        );
      }
      expect(await (await profile.file).readAsString(), 'proxies: []');
    },
  );

  test(
    'aliased settings are checked after merge and credentials never become labels',
    () async {
      final parsed = await _parse('''
proxies:
  - <<: {type: tailscale, auth-key: 'synthetic-value', udp: true}
    name: Work
    hostname: notebook
rules: ["DOMAIN-SUFFIX,ts.net,Work"]
''');
      expect(parsed.node!.settings.hostname, 'notebook');
      expect(utf8.decode(parsed.bytes), isNot(contains('synthetic-value')));
      expect(
        () => checkIosProfileMetadata('synthetic-value.yaml', '', parsed.node),
        throwsA(isA<MessageException>()),
      );
      expect(
        () => checkIosProfileMetadata('', 'https://sub.invalid/$_key', null),
        throwsA(isA<MessageException>()),
      );
    },
  );

  composedTest('iOS leaves TCP keep-alive to the profile or Core', () async {
    const desktop = PatchClashConfig(disableKeepAlive: true);
    final defaults = await composedWithPatch(
      {},
      os: 'ios',
      patchConfig: desktop,
    );
    expect(defaults['disable-keep-alive'], isFalse);
    expect(defaults['keep-alive-idle'], 0);
    expect(defaults['keep-alive-interval'], 0);

    final profile = await composedWithPatch({
      'disable-keep-alive': true,
      'keep-alive-idle': 120,
      'keep-alive-interval': 45,
    }, os: 'ios');
    expect(profile['disable-keep-alive'], isTrue);
    expect(profile['keep-alive-idle'], 120);
    expect(profile['keep-alive-interval'], 45);
  });

  test(
    'a profile listener cannot survive iOS DNS overrides or displace tunnel DNS',
    () {
      List<PatchEntry> edits(String os) => recipePatchOf(
        PatchInputs(
          patchConfig: const PatchClashConfig(),
          overrides: const ProfileOverrides(
            dns: Dns(
              listen: ':2053',
              listenRoutingMark: 17,
              nameserver: ['9.9.9.9'],
            ),
            dnsOverrideKeys: {
              DnsOverrideKey.listen,
              DnsOverrideKey.listenRoutingMark,
              DnsOverrideKey.nameserver,
            },
          ),
          os: os,
          defaultUA: 'test',
          appendSystemDns: false,
        ),
      );
      final ios = edits('ios');
      final linux = edits('linux');
      for (final path in ['/dns/listen', '/dns/listen-routing-mark']) {
        expect(
          ios.lastWhere((e) => pointerOf(e.path) == path).op,
          PatchOp.delete,
        );
        expect(
          linux.lastWhere((e) => pointerOf(e.path) == path).op,
          PatchOp.replace,
        );
      }
      expect(
        ios.lastWhere((e) => pointerOf(e.path) == '/dns/nameserver').value,
        ['9.9.9.9'],
      );
      final tun =
          ios.lastWhere((e) => pointerOf(e.path) == '/tun').value as Map;
      expect(tun['dns-hijack'], ['any:53']);
    },
  );

  test(
    'DNS rule mode avoids duplicate real-address rules without changing the catch-all',
    () async {
      final parsed = await _parse('''
dns:
  fake-ip-filter-mode: rule
  fake-ip-filter:
    - DOMAIN-SUFFIX,tailscale.com,real-ip
    - DOMAIN-SUFFIX,lab.example,real-ip
    - MATCH,fake-ip
''');
      final data = loadPlainYaml(utf8.decode(parsed.bytes)) as Map;
      expect(data['dns']['fake-ip-filter'], [
        'DOMAIN-SUFFIX,lab.example,real-ip',
        'MATCH,fake-ip',
      ]);
    },
  );

  test(
    'flow-style credentials and managed rule duplicates are removed, not stored in comments',
    () async {
      final result = await _parse('''
proxies: [{type: tailscale, name: Private, auth-key: $_key, hostname: my-device, control-url: 'https://control.invalid/', accept-routes: false}]
rules:
 - DOMAIN-SUFFIX,ts.net,Private
 - DOMAIN-SUFFIX, ts.net, Private
 - IP-CIDR,100.64.0.0/10,REJECT,no-resolve
 - MATCH,DIRECT
''');
      expect(
        result.node!.settings,
        const Tailscale(
          enable: true,
          hostname: 'my-device',
          controlUrl: 'https://control.invalid/',
        ),
      );
      final remaining = loadPlainYaml(utf8.decode(result.bytes)) as Map;
      expect(remaining['rules'], [
        'IP-CIDR,100.64.0.0/10,REJECT,no-resolve',
        'MATCH,DIRECT',
      ]);
      expect(remaining['proxies'], isEmpty);
    },
  );

  test(
    'a plain subscription keeps its source bytes and cannot request a login',
    () async {
      const subscription = '''
# user comment
dns: {enable: true, fake-ip-filter-mode: whitelist, fake-ip-filter: ["+.lan"]}
rules:
  - DOMAIN-SUFFIX,ts.net,REJECT
  - IP-CIDR,100.64.0.0/10,REJECT,no-resolve
  - IP-CIDR6,fd7a:115c:a1e0::/48,REJECT,no-resolve
  - DOMAIN-SUFFIX,auth-key.example.org,DIRECT
  - MATCH,REJECT
''';
      final parsed = await _parse(subscription);
      expect(utf8.decode(parsed.bytes), subscription);
      expect(parsed.node, isNull);
      final mesh = await _parse(
        'mesh: {tailscale: {enable: true, auth-key: $_key}}\n$subscription',
      );
      expect(mesh.node, isNull);
      expect(utf8.decode(mesh.bytes), isNot(contains(_key)));
    },
  );

  test(
    'iOS rules lead the extension rules and fail closed when mesh is disabled',
    () {
      for (final enabled in [false, true]) {
        final entries = _patch(
          Tailscale(enable: enabled, hostname: 'my-phone', authKey: _key),
        );
        final json = jsonEncode(entries);
        expect(json, isNot(contains(_key)));
        expect(json, isNot(contains('test.invalid')));
        final target = enabled ? 'TAILSCALE' : 'REJECT';
        final rules = entries.singleWhere(
          (entry) => pointerOf(entry.path) == '/rules',
        );
        expect(rules.op, PatchOp.prepend);
        expect(rules.value, [
          'DOMAIN-SUFFIX,ts.net,$target',
          'IP-CIDR,100.64.0.0/10,$target,no-resolve',
          'IP-CIDR6,fd7a:115c:a1e0::/48,$target,no-resolve',
          'DOMAIN,one.invalid,DIRECT',
          'DOMAIN,two.invalid,$target',
        ]);
        final mesh = entries.singleWhere(
          (entry) => pointerOf(entry.path) == '/mesh',
        );
        expect(mesh.op, enabled ? PatchOp.replace : PatchOp.delete);
        for (final path in ['/tproxy-port', '/redir-port', '/routing-mark']) {
          expect(
            entries.singleWhere((entry) => pointerOf(entry.path) == path).value,
            0,
          );
        }
      }
    },
  );

  test(
    'the active table counts process and UID rules without losing rule positions',
    () {
      final table = RuleTable.fromJson({
        'rules': [
          {'type': 'ProcessName', 'payload': 'helper.exe'},
          {'type': 'Uid', 'payload': '1000'},
          {'type': 'ProcessPathRegex', 'payload': 'example'},
          {'type': 'Domain', 'payload': 'process.example.org'},
        ],
      });
      expect(table.processRules, 3);
      expect(
        table.holds(3, type: 'Domain', payload: 'process.example.org'),
        isTrue,
      );
    },
  );

  composedTest(
    'Concord retains implicit fake-IP defaults and never reverses whitelist semantics',
    () async {
      Future<List> filters([Map<String, Object?> dns = const {}]) async {
        final result = await composedWithPatch({
          'dns': {
            'enable': true,
            'nameserver': ['1.1.1.1'],
            ...dns,
          },
        }, os: 'ios');
        return result['dns']['fake-ip-filter'] as List;
      }

      expect(
        await filters(),
        containsAll([
          'www.msftconnecttest.com',
          '+.tailscale.com',
          '+.tailscale.io',
        ]),
      );
      expect(
        await filters({
          'fake-ip-filter-mode': 'whitelist',
          'fake-ip-filter': ['*.example.org'],
        }),
        ['*.example.org'],
      );
      expect(
        await filters({
          'fake-ip-filter-mode': 'rule',
          'fake-ip-filter': ['MATCH,fake-ip'],
        }),
        [
          'DOMAIN-SUFFIX,tailscale.com,real-ip',
          'DOMAIN-SUFFIX,tailscale.io,real-ip',
          'MATCH,fake-ip',
        ],
      );
    },
  );

  composedTest(
    'iOS clears only a proxy resolver pointing at the removed DNS listener',
    () async {
      final dir = await Directory.systemTemp.createTemp('ios-dns');
      addTearDown(() => dir.delete(recursive: true));
      const proxy = 'proxy-server-nameserver';
      const policy = 'proxy-server-nameserver-policy';
      const self = ['127.0.0.1:5358'];
      Future<Object?> composed(
        Map<String, Object?> changes, {
        Map<String, Object?> refreshed = const {},
        ProfileOverrides overrides = const ProfileOverrides(),
      }) async {
        final dns = {
          'enable': true,
          'listen': '0.0.0.0:5358',
          'nameserver': ['192.0.2.1'],
          proxy: self,
          ...changes,
        };
        final file = File('${dir.path}/source.yaml');
        await file.writeAsString(yaml.encode({'dns': dns}));
        final result = await composedByCore(
          {
            'dns': {...dns, ...refreshed},
          },
          [
            ...await iosSourcePatch(file.path, overrides),
            ...recipePatchOf(
              PatchInputs(
                patchConfig: const PatchClashConfig(),
                appendSystemDns: false,
                defaultUA: 'test',
                overrides: overrides,
                os: 'ios',
              ),
            ),
          ],
        );
        return (result['dns'] as Map)[proxy] ?? [];
      }

      const rulesOff = ProfileOverrides(
        dns: Dns(respectRules: false),
        dnsOverrideKeys: {DnsOverrideKey.respectRules},
      );
      const rulesOn = ProfileOverrides(
        dns: Dns(respectRules: true),
        dnsOverrideKeys: {DnsOverrideKey.respectRules},
      );
      const other = ['192.0.2.3'];
      const both = [...self, ...other];

      expect(await composed({}), isEmpty);
      expect(await composed({proxy: 'udp://127.0.0.1:5358'}), isEmpty);
      expect(
        await composed({'respect-rules': true}, overrides: rulesOff),
        isEmpty,
      );
      expect(await composed({'respect-rules': true}), self);
      expect(await composed({}, overrides: rulesOn), self);
      expect(
        await composed({
          policy: {'+.example.org': '192.0.2.4'},
        }),
        self,
      );
      expect(await composed({proxy: both}), both);
      expect(await composed({'listen': '0.0.0.0:53'}), self);
      expect(await composed({}, refreshed: {proxy: other}), other);
    },
  );

  composedTest(
    'iOS removes only standalone process rules and guards against a refresh',
    () async {
      final dir = await Directory.systemTemp.createTemp('ios-rules');
      addTearDown(() => dir.delete(recursive: true));
      const keep = [
        'DOMAIN,process-name.example,DIRECT',
        'OR,((PROCESS-NAME,app),(DOMAIN,example.org)),REJECT',
        'AND,((PROCESS-NAME,app),(NETWORK,TCP)),DIRECT',
        'NOT,((PROCESS-PATH,/bin/helper)),REJECT',
        'MATCH,DIRECT',
      ];
      final rules = [
        'PROCESS-NAME,app,DIRECT',
        keep.first,
        'PROCESS-PATH,/bin/app,DIRECT',
        'PROCESS-NAME-REGEX,^app,REJECT',
        'PROCESS-PATH-REGEX,.*,DIRECT',
        'PROCESS-NAME-WILDCARD,app*,REJECT',
        'PROCESS-PATH-WILDCARD,/bin/*,DIRECT',
        'UID,1000,REJECT',
        ...keep.skip(1),
      ];
      final file = File('${dir.path}/source.yaml');
      await file.writeAsString(yaml.encode({'rules': rules}));
      final patch = await iosSourcePatch(file.path, const ProfileOverrides());
      final result = await composedByCore({'rules': rules}, patch);
      expect(result['rules'], keep);

      const replacement = 'DOMAIN,refreshed.example,REJECT';
      final refreshed = await composedByCore({
        'rules': [replacement, 'MATCH,DIRECT'],
      }, patch);
      expect(refreshed['rules'], [replacement, 'MATCH,DIRECT']);

      const escaped =
          r'rules: ["PROCESS\u002dNAME-REGEX,.*,DIRECT", "MATCH,REJECT"]';
      await file.writeAsString(escaped);
      final decoded = await composedByCore(
        loadPlainYaml(escaped)! as Map<String, Object?>,
        await iosSourcePatch(file.path, const ProfileOverrides()),
      );
      expect(decoded['rules'], ['MATCH,REJECT']);
    },
  );

  composedTest(
    'Concord composes generated YAML with one pair of exclusions and no duplicate rules',
    () async {
      final parsed = await _parse(_daily);
      final source =
          loadPlainYaml(utf8.decode(parsed.bytes))! as Map<String, Object?>;
      final dir = await Directory.systemTemp.createTemp('ios-daily');
      addTearDown(() => dir.delete(recursive: true));
      final file = await File(
        '${dir.path}/source.yaml',
      ).writeAsBytes(parsed.bytes);
      final composed = await composedByCore(source, [
        ...await iosSourcePatch(file.path, const ProfileOverrides()),
        ..._patch(parsed.node!.settings),
      ]);
      expect(composed['rules'], [
        ...dailyTailnetRules('TAILSCALE'),
        'DOMAIN,one.invalid,DIRECT',
        'DOMAIN,two.invalid,TAILSCALE',
        'DOMAIN-SUFFIX,example.org,Default',
        'MATCH,DIRECT',
      ]);
      expect(composed['dns']['fake-ip-filter'], [
        '+.lan',
        '+.tailscale.com',
        '+.tailscale.io',
      ]);
      expect(composed['dns']['nameserver'], ['1.1.1.1']);
      expect(composed['dns']['listen'] ?? '', isEmpty);
      expect(composed['dns']['listen-routing-mark'] ?? 0, 0);
      expect(composed['tun']['dns-hijack'], ['any:53']);
      expect(jsonEncode(composed), isNot(contains(_key)));
    },
  );
}
