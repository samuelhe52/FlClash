import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/dns.dart';
import 'package:fl_clash/views/config/override.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

void main() {
  testWidgets(
    'iOS hides restored listener settings and does not offer them in DNS quick edit',
    (tester) async {
      const keys = {
        DnsOverrideKey.listen,
        DnsOverrideKey.listenRoutingMark,
        DnsOverrideKey.respectRules,
      };
      const dns = Dns(
        listen: ':1053',
        listenRoutingMark: 17,
        respectRules: true,
      );
      const profile = Profile(
        id: 1,
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
        overrides: ProfileOverrides(dns: dns, dnsOverrideKeys: keys),
      );
      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWith(() => TestProfiles([profile])),
          patchClashConfigProvider.overrideWithBuild(
            (_, _) => const PatchClashConfig(dns: dns, dnsOverrideKeys: keys),
          ),
        ],
      );
      globalState.container = container;
      addTearDown(container.dispose);
      final custom = DnsView.profile(1);
      for (final view in [const DnsView(), custom]) {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: TestApp(child: view),
          ),
        );
        await tester.pump();
        final l = currentAppLocalizations;
        expect(find.text(l.listen), findsNothing);
        expect(find.text(l.listenRoutingMark), findsNothing);
        expect(find.text(l.respectRules), findsOneWidget);
      }
      final edit = custom.spec as OverrideQuickEdit<DnsOverrideKey, Dns>;
      final yaml = edit.overrideYaml(dns, keys);
      expect(yaml, contains('respect-rules: true'));
      expect(yaml, isNot(contains('listen')));
      expect(
        () => edit.applyOverrideYaml(dns, 'listen: :53'),
        throwsUnsupportedError,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
