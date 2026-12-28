import 'dart:convert';

import 'package:fl_clash/common/cidr.dart';
import 'package:fl_clash/core/ios/tunnel_options.dart';
import 'package:fl_clash/models/clash_config.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _encoded(
  List<String> routeAddress, {
  int mtu = 1400,
  bool tailscale = false,
}) =>
    jsonDecode(
          encodeTunnelOptions(
            mtu: mtu,
            congestionController: 'bbr',
            routeAddress: routeAddress,
            tailscale: tailscale,
            acceptRoutes: true,
          ),
        )
        as Map<String, dynamic>;

void main() {
  test('the desktop default maps to mobile MTU without changing overrides', () {
    expect(_encoded(const [], mtu: defaultTunMtu)['mtu'], 1500);
    expect(_encoded(const [], mtu: 1280)['mtu'], 1280);
    expect(_encoded(const [], mtu: 65535)['mtu'], 65535);
    expect(_encoded(const [])['congestionController'], 'bbr');
  });

  test('everything routed leaves nothing out', () {
    final options = _encoded(const ['0.0.0.0/0', '::/0']);
    expect(options['includedRoutes'], ['0.0.0.0/0', '::/0']);
    expect(options['excludedRoutes'], isEmpty);
  });

  test('bypassed private routes are left out, the public ones are not', () {
    final options = _encoded(
      subtractCidrs(const [], privateRouteAddress, wholeWhenEmpty: true),
    );
    expect(options['includedRoutes'], ['0.0.0.0/0', '::/0']);
    expect(
      options['excludedRoutes'],
      containsAll(['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16']),
    );
    expect(options['excludedRoutes'], contains('fc00::/7'));
    for (final kept in [
      '0.0.0.0/8',
      'fe80::/10',
      'ff00::/8',
      '198.18.0.0/15',
    ]) {
      expect(options['excludedRoutes'], isNot(contains(kept)));
    }
  });

  test('chosen routes leave out the rest of their family alone', () {
    final options = _encoded(const ['128.0.0.0/1']);
    expect(options['includedRoutes'], ['0.0.0.0/0']);
    expect(
      subtractCidrs(
        const ['1.0.0.0/8', '200.0.0.0/8'],
        [...(options['excludedRoutes'] as List).cast<String>()],
      ),
      ['200.0.0.0/8'],
    );
  });

  test('no route at all takes nothing', () {
    final options = _encoded(const []);
    expect(options['includedRoutes'], isEmpty);
    expect(options['excludedRoutes'], isEmpty);
  });

  test('mesh routing is live; the base routes still require a restart', () {
    const route = ['192.0.2.0/24'];
    final off = _encoded(route);
    final on = _encoded(route, tailscale: true);
    expect(on['tailscale'], isTrue);
    expect(on['acceptRoutes'], isTrue);
    expect(off['acceptRoutes'], isFalse);
    expect(needsTunnelRestart(jsonEncode(off), jsonEncode(on)), isFalse);
    expect(
      needsTunnelRestart(jsonEncode(on), jsonEncode(_encoded(['::/0']))),
      isTrue,
    );
  });
}
