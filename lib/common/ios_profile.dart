import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';
import 'package:yaml/yaml.dart' show YamlException, yamlWarningCallback;

import 'app_localizations.dart';
import 'exception.dart';
import 'recipe.dart';
import 'yaml.dart';

const tailnetRealAddresses = ['+.tailscale.com', '+.tailscale.io'];
const tailnetRealAddressRules = [
  'DOMAIN-SUFFIX,tailscale.com,real-ip',
  'DOMAIN-SUFFIX,tailscale.io,real-ip',
];

List<String> dailyTailnetRules(String target) => [
  'DOMAIN-SUFFIX,ts.net,$target',
  'IP-CIDR,100.64.0.0/10,$target,no-resolve',
  'IP-CIDR6,fd7a:115c:a1e0::/48,$target,no-resolve',
];

final class ImportedTailnet {
  ImportedTailnet(this.settings, this._key);

  final Tailscale settings;
  String? _key;

  bool get hasKey => _key != null;

  String? takeKey() {
    final key = _key;
    _key = null;
    return key;
  }
}

typedef IosProfile = ({
  Uint8List bytes,
  ImportedTailnet? node,
  int processRules,
  bool removedMesh,
});

enum _Issue implements Exception { profile, node, reference }

Future<List<PatchEntry>> iosSourcePatch(
  String source,
  ProfileOverrides overrides,
) async {
  final (rules, dns) = await compute(_inspectSource, source);
  if (dns == null) return rules;
  return [...rules, ..._proxyDnsPatch(dns, overrides)];
}

/// The iOS recipe removes the listener this resolver points at (docs-ai 003.002).
List<PatchEntry> _proxyDnsPatch(
  Map<String, Object?> dns,
  ProfileOverrides overrides,
) {
  final keys = overrides.dnsOverrideKeys;
  final respectRules = keys.contains(DnsOverrideKey.respectRules)
      ? overrides.dns.respectRules
      : dns['respect-rules'] == true;
  final policy = keys.contains(DnsOverrideKey.proxyServerNameserverPolicy)
      ? overrides.dns.proxyServerNameserverPolicy
      : dns['proxy-server-nameserver-policy'];
  // The Core refuses either beside an empty proxy resolver list.
  if (respectRules || (policy is Map && policy.isNotEmpty)) return const [];
  const path = ['dns', 'proxy-server-nameserver'];
  return [
    PatchEntry.replace(
      path,
      const <String>[],
      condition: PatchCondition.equals(path, dns[path.last]),
    ),
  ];
}

(List<PatchEntry>, Map<String, Object?>?) _inspectSource(String path) {
  final Object? root;
  final bool checkRules;
  final bool checkDns;
  try {
    final text = File(path).readAsStringSync();
    checkRules = _processType.hasMatch(text) || text.contains(r'\');
    checkDns =
        text.contains('proxy-server-nameserver') && text.contains('127.0.0.1:');
    if (!checkRules && !checkDns) return (const [], null);
    yamlWarningCallback = (_, [_]) {};
    root = loadPlainYaml(text);
  } on FileSystemException {
    return (const [], null);
  } on FormatException {
    return (const [], null);
  }
  final edits = <PatchEntry>[];
  if (root case {'rules': final List rules} when checkRules) {
    // A refresh can replace a rule between inspection and apply (docs-ai 004.002).
    for (var i = rules.length - 1; i >= 0; i--) {
      final rule = rules[i];
      if (rule is! String || !isIosProcessRule(rule)) continue;
      final path = ['rules', '$i'];
      edits.add(
        PatchEntry.delete(path, condition: PatchCondition.equals(path, rule)),
      );
    }
  }
  if (root case {'dns': final Map<String, Object?> dns} when checkDns) {
    final server = switch (dns['proxy-server-nameserver']) {
      [final String only] || final String only => only,
      _ => null,
    };
    final port = RegExp(
      r'^(?:0\.0\.0\.0|127\.0\.0\.1):(\d+)$',
    ).firstMatch('${dns['listen']}')?[1];
    if (port != null &&
        (server == '127.0.0.1:$port' || server == 'udp://127.0.0.1:$port')) {
      return (edits, dns);
    }
  }
  return (edits, null);
}

Future<IosProfile> prepareIosProfile(Uint8List bytes) async {
  try {
    return await compute(_prepare, bytes);
  } on _Issue catch (issue) {
    final l = currentAppLocalizations;
    throw MessageException(switch (issue) {
      _Issue.profile => l.importConfigInvalid,
      _Issue.node => l.iosTailnetInvalid,
      _Issue.reference => l.iosTailnetReference,
    });
  }
}

const _processAction = r'(?:PROCESS-(?:NAME|PATH)(?:-REGEX|-WILDCARD)?|UID)';
final _processRule = RegExp(
  '(?:^|\\()\\s*$_processAction\\s*,',
  caseSensitive: false,
);
final _processType = RegExp(
  '\\b$_processAction\\s*(?:,|\$)',
  caseSensitive: false,
);

bool isIosProcessRule(String actionOrRule) =>
    _processType.matchAsPrefix(actionOrRule.trimLeft()) != null;

final _keyPrefix = RegExp(r'tskey-', caseSensitive: false);
final _secret = RegExp(r'tskey-|\bauth[-_]key\s*[:=]', caseSensitive: false);
final _authField = RegExp(r'^auth[-_]key$', caseSensitive: false);
final _deviceLabel = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');

bool validIosDeviceName(String text) =>
    _deviceLabel.hasMatch(text) && !_secret.hasMatch(text);

void checkIosProfileMetadata(String label, String url, ImportedTailnet? node) {
  final key = node?._key;
  if (_keyPrefix.hasMatch(label) ||
      _keyPrefix.hasMatch(url) ||
      (key != null && (label.contains(key) || url.contains(key)))) {
    throw MessageException(currentAppLocalizations.iosTailnetInvalid);
  }
}

IosProfile _prepare(Uint8List bytes) {
  // Parser diagnostics, including warnings, can quote the line with the key.
  yamlWarningCallback = (_, [_]) => throw _Issue.profile;
  final String text;
  final Object? root;
  try {
    text = utf8.decode(bytes);
    root = loadPlainYaml(text);
  } on YamlException {
    throw _Issue.profile;
  } on FormatException {
    throw _Issue.profile;
  }
  if (root is! Map<String, Object?>) {
    if (_secret.hasMatch(text)) throw _Issue.node;
    return (bytes: bytes, node: null, processRules: 0, removedMesh: false);
  }
  ImportedTailnet? node;
  String? name;
  if (root['proxies'] case final List proxies) {
    for (final proxy in proxies.whereType<Map>()) {
      if (proxy['type']?.toString().toLowerCase() != 'tailscale') continue;
      name = _string(proxy, 'name');
      if (name.isEmpty ||
          name.contains(',') ||
          RuleTarget.builtinTargets.contains(name)) {
        throw _Issue.node;
      }
      node = _readNode(proxy);
      proxies.remove(proxy);
      break;
    }
  }
  final managed = {
    if (name != null) ...dailyTailnetRules(name),
    ...dailyTailnetRules(tailscaleOutbound),
  };
  final removedMesh = root.remove('mesh') != null;
  var rewrite = removedMesh || node != null || _secret.hasMatch(text);
  var processRules = 0;
  if (root['rules'] case final List rules) {
    final before = rules.length;
    rules.removeWhere((rule) {
      if (rule is! String) return false;
      if (_processRule.hasMatch(rule)) processRules++;
      if (!rule.contains('ts.net') &&
          !rule.contains('100.64.0.0') &&
          !rule.contains('fd7a:115c:a1e0:')) {
        return false;
      }
      return managed.contains(rule.split(',').map((s) => s.trim()).join(','));
    });
    rewrite |= rules.length != before;
  }
  final dns = root['dns'];
  if (dns case {'fake-ip-filter': final List filters}) {
    final managedFilters = switch (dns['fake-ip-filter-mode']) {
      'rule' => tailnetRealAddressRules,
      'blacklist' || null => tailnetRealAddresses,
      _ => null,
    };
    if (managedFilters != null) {
      final before = filters.length;
      filters.removeWhere(managedFilters.contains);
      rewrite |= filters.length != before;
    }
  }
  _checkRemainder(root, name, node?._key);
  return (
    bytes: rewrite ? utf8.encode(yaml.encode(root)) : bytes,
    node: node,
    processRules: processRules,
    removedMesh: removedMesh,
  );
}

String _string(Map proxy, String field) {
  final value = proxy[field] ?? '';
  if (value is! String || value.contains('\x00')) throw _Issue.node;
  return value.trim();
}

ImportedTailnet _readNode(Map proxy) {
  const fields = {
    'type',
    'name',
    'auth-key',
    'hostname',
    'state-dir',
    'control-url',
    'ephemeral',
    'accept-routes',
    'udp',
  };
  if (!proxy.keys.every(fields.contains) ||
      (proxy['udp'] ?? true) != true ||
      (proxy['ephemeral'] ?? false) != false ||
      (proxy['accept-routes'] ?? true) is! bool) {
    throw _Issue.node;
  }
  final key = _string(proxy, 'auth-key');
  final host = _string(proxy, 'hostname');
  final control = _string(proxy, 'control-url');
  if (host.isNotEmpty && !validIosDeviceName(host)) {
    throw _Issue.node;
  }
  if (control.isNotEmpty) {
    final url = Uri.tryParse(control);
    if (url == null ||
        url.scheme != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.hasFragment) {
      throw _Issue.node;
    }
  }
  _checkRemainder([control, host], null, key.isEmpty ? null : key);
  return ImportedTailnet(
    Tailscale(
      enable: true,
      hostname: host,
      controlUrl: control,
      acceptRoutes: proxy['accept-routes'] as bool? ?? true,
    ),
    key.isEmpty ? null : key,
  );
}

void _checkRemainder(Object? value, String? name, String? key) {
  switch (value) {
    case Map():
      if (value['type']?.toString().toLowerCase() == 'tailscale') {
        throw _Issue.node;
      }
      for (final entry in value.entries) {
        if (entry.key is String && _authField.hasMatch(entry.key as String)) {
          throw _Issue.node;
        }
        _checkRemainder(entry.key, null, key);
        _checkRemainder(entry.value, name, key);
      }
    case List():
      for (final item in value) {
        _checkRemainder(item, name, key);
      }
    case String():
      if (_secret.hasMatch(value) || (key != null && value.contains(key))) {
        throw _Issue.node;
      }
      if (name != null &&
          value.contains(name) &&
          value.split(RegExp(r'[,#&()]')).any((s) => s.trim() == name)) {
        throw _Issue.reference;
      }
  }
}
