import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/core/api/mapping.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../api/schema_core.dart';

void main() {
  test('live iOS edits leave the packet tunnel and process lookup alone', () {
    final patch = configPatchOf(
      const PatchClashConfig(
        tun: Tun(enable: true, device: 'utun9'),
        findProcessMode: FindProcessMode.always,
        mode: Mode.global,
        mixedPort: 7899,
        logLevel: LogLevel.debug,
        allowLan: true,
        secret: 'sample',
      ),
      authentication: const ['user:pass'],
      hostCredential: 'host:secret',
      options: const CoreOptions(testUrl: 'https://a.test/generate_204'),
      os: 'ios',
    ).toJson();
    expect(patch, isNot(contains('tun')));
    expect(patch, isNot(contains('findProcessMode')));
    expect(patch['mode'], 'global');
    final file = File('test/fixtures/sent_config/patch_ios.json');
    final actual = '${const JsonEncoder.withIndent('  ').convert(patch)}\n';
    if (autoUpdateGoldenFiles) file.writeAsStringSync(actual);
    expect(actual, file.readAsStringSync());
    expect(
      ApiSchema.load().validate(patch, {r'$ref': r'#/$defs/ConfigPatchParams'}),
      isEmpty,
    );
  });
}
