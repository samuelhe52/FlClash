part of '../action.dart';

typedef TailnetPick = ({Profile profile, String? name, bool Function() valid});

// Drift reads dates back in whole seconds after the optimistic put.
bool _sameRevision(Profile profile, int? milliseconds) {
  final saved = profile.lastUpdateDate?.millisecondsSinceEpoch;
  return milliseconds == saved ||
      saved != null && milliseconds == saved ~/ 1000 * 1000;
}

bool _matchesImport(Profile profile, Profile? current) =>
    current != null &&
    current.id == profile.id &&
    current.type == profile.type &&
    current.url == profile.url &&
    current.ageSecretKey == profile.ageSecretKey &&
    _sameRevision(profile, current.lastUpdateDate?.millisecondsSinceEpoch);

mixin _SetupTailnet on _$SetupAction {
  SerialTaskScheduler get _setupScheduler;
  RunMark get _runMark;
  void applyProfileDebounce({bool silence, bool force});
  CoreController get _core;
  Future<SetupResult> _applyQueued({bool silence});

  void Function()? _discardImport;
  void Function(Profile previous, Profile touched)? _finishCustomEdit;

  Future<void> reviewIosProfile(
    Profile profile,
    ImportedTailnet? node,
    int processRules,
  ) async {
    final l = currentAppLocalizations;
    final warnings = [
      if (processRules > 0) l.iosProcessRules(processRules),
      if (ref.read(patchClashConfigProvider).mode != Mode.rule)
        l.iosTailnetMode,
    ];
    if (node == null) {
      if (warnings.isNotEmpty) {
        await dialogs.showAlert(
          title: profile.realLabel,
          message: TextSpan(text: warnings.join('\n\n')),
        );
      }
      return;
    }
    final previous = ref.read(tailscaleSettingProvider);
    final selected = ref.read(currentProfileIdProvider);
    final hostname = node.settings.hostname.takeFirstValid([
      previous.hostname,
      if (node.settings.hostname.isEmpty && previous.hostname.isEmpty)
        await ref.read(tailnetDefaultHostnameProvider.future),
      'flclash',
    ]);
    final settings = node.settings.copyWith(hostname: hostname);
    final approved = await dialogs.showMessage(
      title: l.tailnetSettings,
      message: TextSpan(
        text: [
          l.iosTailnetImport,
          [
            '${l.profile}: ${profile.realLabel}',
            '${l.deviceName}: $hostname',
            '${l.controlServer}: ${settings.controlUrl.isEmpty ? l.tailnetOfficial : settings.controlUrl}',
            '${l.ephemeralDevice}: ${l.no}',
            '${l.acceptSubnetRoutes}: ${settings.acceptRoutes ? l.yes : l.no}',
            '${l.tailnetInboundPorts}: ${l.none}',
            l.tailnetNoExit,
          ].join('\n'),
          if (node.hasKey) l.iosTailnetKey else l.iosTailnetLogin,
          ...warnings,
        ].join('\n\n'),
      ),
      cancelText: l.iosTailnetKeep,
      confirmText: l.enableTailscale,
    );
    if (approved != true || !ref.mounted) {
      node.takeKey();
      return;
    }
    await _setupScheduler.run(() async {
      if (!ref.mounted ||
          ref.read(tailscaleSettingProvider) != previous ||
          ref.read(currentProfileIdProvider) != selected ||
          !_matchesImport(profile, ref.read(profileProvider(profile.id)))) {
        node.takeKey();
        return;
      }
      _discardImport?.call();
      ref.read(tailscaleSettingProvider.notifier).value = settings;
      ref.read(currentProfileIdProvider.notifier).value = profile.id;
      if (node.hasKey) _waitForLogin(profile, settings, node);
    });
  }

  void _waitForLogin(
    Profile profile,
    Tailscale settings,
    ImportedTailnet node,
  ) {
    late final ProviderSubscription<AsyncValue<MeshStatus?>> status;
    late final ProviderSubscription<Tailscale> identity;
    late final ProviderSubscription<int?> selected;
    late final ProviderSubscription<Profile?> revision;
    late final void Function() unregister;

    void discard() {
      unregister();
      status.close();
      identity.close();
      selected.close();
      revision.close();
      node.takeKey();
      _discardImport = null;
      _finishCustomEdit = null;
    }

    Future<void> wake() async {
      try {
        await _core.api.wakeTailnet();
      } catch (_) {
        if (!ref.mounted || !node.hasKey) return;
        discard();
        dialogs.showBanner(
          currentAppLocalizations.tailnetLoginFailed,
          level: BannerLevel.error,
        );
      }
    }

    void changed(MeshStatus? current) {
      if (current == null || !node.hasKey) return;
      final applied = globalState.appliedConfig;
      if (applied is! AppliedRunning ||
          applied.built.inputs.$1.profileId != profile.id ||
          !_sameRevision(
            profile,
            applied.built.inputs.$1.profileLastUpdateDate,
          ) ||
          applied.built.inputs.$2.tailscale != settings) {
        return;
      }
      if (current.state == MeshState.onDemand) {
        unawaited(wake());
      } else if (current.state == MeshState.running ||
          current.state == MeshState.needsApproval) {
        discard();
      } else if (current.state == MeshState.needsLogin &&
          (current.login is MeshLoginReady ||
              current.login is MeshLoginFailed)) {
        final key = node.takeKey()!;
        discard();
        unawaited(_loginWithKey(settings, key));
      }
    }

    _discardImport = discard;
    unregister = ref.onDispose(() {
      node.takeKey();
    });
    identity = ref.listen(tailscaleSettingProvider, (_, _) => discard());
    selected = ref.listen(currentProfileIdProvider, (_, _) => discard());
    if (profile.type == ProfileType.custom) {
      // Only the editor's closing stamp may advance a pending import.
      _finishCustomEdit = (previous, touched) {
        if (_matchesImport(profile, previous)) {
          profile = touched;
          _finishCustomEdit = null;
        }
      };
    }
    revision = ref.listen(profileProvider(profile.id), (_, next) {
      if (!_matchesImport(profile, next)) discard();
    });
    status = ref.listen(
      tailnetStatusProvider,
      (_, next) => changed(next.current),
    );
    changed(status.read().current);
  }

  Future<void> _loginWithKey(Tailscale settings, String key) async {
    final accepted = await loginIosTailnet(
      hostname: settings.hostname,
      controlURL: settings.controlUrl,
      authKey: key,
    );
    if (!accepted && ref.mounted) {
      dialogs.showBanner(
        currentAppLocalizations.tailnetLoginFailed,
        level: BannerLevel.error,
      );
    }
  }

  bool _accepts(TailnetPick pick) {
    final (:profile, :name, :valid) = pick;
    final row = ref.read(currentProfileProvider);
    if (!valid() ||
        row?.id != profile.id ||
        row?.overrides.tailscaleDialerProxy !=
            profile.overrides.tailscaleDialerProxy) {
      return false;
    }
    if (name == null) return true;
    final targets = ref.read(tailnetTargetsProvider(profile.id));
    return targets.value?.contains(name) == true;
  }

  Future<void> updateTailnet(
    Object Function(Tailscale) select,
    Tailscale Function(Tailscale) edit, {
    TailnetPick? pick,
    required Future<bool> Function(
      MeshState? state,
      bool disabling,
      bool identity,
    )
    confirm,
  }) async {
    final original = ref.read(tailscaleSettingProvider);
    final proposed = edit(original);
    if (pick == null && original == proposed) return;
    final asked = _runMark;
    final session = _core.session;
    if (proposed.enable &&
        (proposed.hostname.isEmpty ||
            appliedTailnet?.hostname.isEmpty == true)) {
      try {
        await ref.read(tailnetDefaultHostnameProvider.future);
      } catch (_) {
        // An unresolved default cannot establish that the two nodes are the same.
      }
    }
    ({
      Record registration,
      MeshState? phase,
      (String, String?)? boundNode,
      bool disabling,
      bool identity,
    })?
    approved;
    while (ref.mounted) {
      final question = await _setupScheduler.run(() async {
        final run = _runMark;
        if (!ref.mounted ||
            run.request != asked.request ||
            run.confirmedStart != asked.confirmedStart ||
            _core.session != session) {
          return null;
        }
        final current = ref.read(tailscaleSettingProvider);
        final boundToNetwork =
            original.enable ||
            current.enable ||
            proposed.exitNode != original.exitNode;
        if (select(current) != select(original) ||
            boundToNetwork && current.registration != original.registration) {
          return null;
        }
        if (pick != null && !_accepts(pick)) return null;
        final next = edit(current);
        final active =
            ref.read(coreStatusProvider) == CoreStatus.connected && run.settled
            ? appliedTailnet
            : null;
        final status = active?.enable == true
            ? ref.read(tailnetStatusProvider).current
            : null;
        final via = switch (globalState.appliedConfig) {
          AppliedRunning(:final via) when pick != null => via,
          _ => null,
        };
        final evidence = (
          registration: (active?.registration, current.registration, via),
          phase: status?.state,
          boundNode: status?.localNode ?? approved?.boundNode,
          disabling: !next.enable,
          identity: (active ?? current).registration != next.registration,
        );
        if (approved != null &&
            (approved.registration != evidence.registration ||
                approved.boundNode != null &&
                    approved.boundNode != evidence.boundNode)) {
          return null;
        }
        if ((current.enable || next.enable) &&
            !_unaffected(active, next, via != pick?.name) &&
            evidence != approved) {
          return evidence;
        }
        if (pick == null) {
          ref.read(tailscaleSettingProvider.notifier).value = next;
        } else {
          final profiles = ref.read(profilesProvider.notifier);
          profiles.updateProfile(
            pick.profile.id,
            (p) => p.copyWith(
              overrides: p.overrides.copyWith(tailscaleDialerProxy: pick.name),
            ),
          );
          if (current.enable) applyProfileDebounce(silence: true);
        }
        return null;
      });
      if (question == null) return;
      if (!await confirm(
        question.phase,
        question.disabling,
        question.identity,
      )) {
        return;
      }
      approved = question;
    }
  }

  bool _unaffected(Tailscale? active, Tailscale next, bool changedPath) {
    if (_runMark.idle && ref.read(initProvider)) return true;
    if (active == null) return false;
    if (!active.enable) return true;
    if (!next.enable || changedPath) return false;
    if (active.hostname.isNotEmpty && next.hostname.isNotEmpty) {
      return active.withoutInbound == next.withoutInbound;
    }
    final name = ref.read(tailnetDefaultHostnameProvider).asData?.value;
    if (name == null || name.isEmpty) return false;
    Tailscale resolve(Tailscale s) =>
        (s.hostname.isEmpty ? s.copyWith(hostname: name) : s).withoutInbound;
    return resolve(active) == resolve(next);
  }

  Future<bool> selectTailnetExit(MeshPeer? peer) async {
    final wanted = ref.read(tailscaleSettingProvider);
    final address = peer?.addrs.firstOrNull ?? '';
    final run = _runMark.request;
    final session = _core.session;
    final node = ref.read(tailnetStatusProvider).current?.localNode;
    late final ProviderSubscription<AsyncValue<MeshStatus?>> watch;
    watch = ref.listen(tailnetStatusProvider, (_, next) {
      if (next.current?.state != MeshState.running ||
          next.current?.localNode != node) {
        watch.close();
      }
    });
    bool eligible() {
      if (watch.closed ||
          run != _runMark.request ||
          _core.session != session ||
          ref.read(tailscaleSettingProvider) != wanted ||
          !ref.read(tailnetAppliedProvider)) {
        return false;
      }
      final status = watch.read().current;
      return status != null &&
          status.state == MeshState.running &&
          (peer == null ||
              address.isNotEmpty &&
                  status.peers.any(
                    (p) =>
                        p.id == peer.id &&
                        p.online &&
                        p.exitOption &&
                        p.addrs.contains(address),
                  ));
    }

    try {
      return await _setupScheduler.run(() async {
        if (!eligible()) return false;
        final settings = ref.read(tailscaleSettingProvider.notifier);
        settings.update((current) => current.copyWith(exitNode: address));
        if (await _applyQueued(silence: true) is SetupApplied) return true;
        // A Core that never answered may have taken it.
        if (globalState.appliedConfig is! AppliedUnknown) {
          settings.update(
            (current) => current.exitNode == address
                ? current.copyWith(exitNode: wanted.exitNode)
                : current,
          );
        }
        return false;
      });
    } finally {
      watch.close();
    }
  }
}
