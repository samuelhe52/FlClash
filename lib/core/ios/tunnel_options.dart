import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:fl_clash/common/cidr.dart';
import 'package:fl_clash/models/clash_config.dart';

const _families = ['0.0.0.0/0', '::/0'];

const _systemRoutes = ['0.0.0.0/8', 'fe80::/10', 'ff00::/8'];

int extensionMtu(int mtu) => mtu == defaultTunMtu ? 1500 : mtu;

bool needsTunnelRestart(String? running, String desired) {
  if (running == desired) return false;
  if (running == null) return true;
  Map base(String options) => (jsonDecode(options) as Map)
    ..remove('tailscale')
    ..remove('acceptRoutes');
  return !const DeepCollectionEquality().equals(base(running), base(desired));
}

String encodeTunnelOptions({
  required int mtu,
  required String congestionController,
  required List<String> routeAddress,
  required bool tailscale,
  required bool acceptRoutes,
}) {
  final included = [
    for (final family in _families)
      if (routeAddress.any((cidr) => cidr.contains(':') == (family == '::/0')))
        family,
  ];
  return jsonEncode({
    'mtu': extensionMtu(mtu),
    'congestionController': congestionController,
    'tailscale': tailscale,
    'acceptRoutes': tailscale && acceptRoutes,
    'includedRoutes': included,
    'excludedRoutes': subtractCidrs(included, [
      ...routeAddress,
      ..._systemRoutes,
    ]),
  });
}
