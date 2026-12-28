part of '../action.dart';

mixin _IosSetup on _$SetupAction {
  IosCore? get _ios => ref.read(iosCoreProvider);
  SerialTaskScheduler get _setupScheduler;
  RunLedger get _runs;
  RunClock get _clock;
  SetupConfigApplier get _applier;
  DateTime? _confirmedStart;
  Future<bool>? _iosCommand;
  void _clearTraffic();
  Future<bool> inputsApplied();
  Future<bool> applyProfile({bool silence, bool force});
  Future<SetupResult> _applyQueued({bool silence, bool force});

  Future<void> publishTunnelOptions() => _setupScheduler.run(() async {
    if (_ios case final ios?) await _publishIos(ios);
  });

  Future<void> refreshTunnel({String? error}) => _setupScheduler.run(() async {
    final ios = _ios;
    if (ios == null) return;
    final before = ios.running.value;
    final CoreMove? move;
    try {
      move = await ios.refresh();
    } catch (failure) {
      _observeIos(ios);
      ref.read(coreActionProvider.notifier)._markStopped(failure);
      rethrow;
    }
    if (before != null && ios.running.value == null && error != null) {
      dialogs.showBanner(error, level: BannerLevel.error);
    }
    await _followIos(ios, move);
  });

  Future<bool> _restartIos(IosCore core) => _setupScheduler.run(() async {
    final action = ref.read(coreActionProvider.notifier);
    try {
      if (!await action._relaunch()) return false;
      _observeIos(core);
      return await _applyQueued(force: true) is SetupApplied;
    } catch (error) {
      action._markStopped(error);
      rethrow;
    }
  });

  Future<void> _initIos(IosCore core) async {
    final subscription = core.changes.listen((error) {
      unawaited(globalState.safeRun(() => refreshTunnel(error: error)));
    });
    ref.onDispose(subscription.cancel);
    _observeIos(core);
    if (ref.read(coreStatusProvider) == CoreStatus.connected) {
      await globalState.safeRun(() async {
        final changed = await _setupScheduler.run(() async {
          final move = await core.refresh();
          if (move == null) return false;
          await _followIos(core, move);
          return true;
        });
        if (!changed) await applyProfile(force: true);
      });
    }
  }

  void _observeIos(IosCore core) {
    final start = core.running.value?.since;
    if (_confirmedStart == start && _runs.latest != null) return;
    final stopped = start == null;
    if (stopped && _confirmedStart != null) _clearTraffic();
    _confirmedStart = start;
    if (ref.read(iosTunnelIntentProvider) == null) {
      _runs.latest = RunRequest(
        phase: stopped ? DispatchPhase.stopped : DispatchPhase.sent,
      );
    }
    _clock.restoreStartTime(start);
    _clock.setRunning(!stopped);
  }

  Future<void> _followIos(IosCore core, CoreMove? move) async {
    _observeIos(core);
    if (move == null && ref.read(coreStatusProvider) == CoreStatus.connected) {
      return;
    }
    final keeps =
        move == null ||
        move.sameCore ||
        switch (globalState.appliedConfig) {
          AppliedRunning(:final key) =>
            move.digest != null && key.digest == move.digest,
          _ => false,
        };
    if (!keeps) _applier.recordConfig(const AppliedUnknown());
    await ref.read(coreActionProvider.notifier)._adoptSession();
    await _applyQueued(silence: true);
  }

  Future<bool> _runIos(IosCore core, bool running) async {
    if (ref.read(isDeveloperBuildProvider)) {
      if (running) await core.checkVpnAvailability();
      return false;
    }
    final pending = ref.read(iosTunnelIntentProvider);
    if (pending == running) return _iosCommand!;
    final request = _runs.latest = RunRequest(
      phase: running ? DispatchPhase.start : DispatchPhase.stop,
    );
    final intent = ref.read(iosTunnelIntentProvider.notifier);
    bool current() => ref.mounted && _runs.isCurrent(request);

    Future<void> adopt(CoreMove? move) async {
      if (ref.mounted && (move != null || _runs.isCurrent(request))) {
        await _followIos(core, move);
      }
    }

    // Stop must reach native even while the previous setup awaits Start.
    final interrupt = !running && pending == true ? core.stopTunnel() : null;
    interrupt?.ignore(); // Its error belongs to the queued command below.
    final command = _iosCommand = _setupScheduler.run(() async {
      try {
        if (interrupt != null) await interrupt;
        if (!current()) return false;
        if (running) {
          await core.checkVpnAvailability();
          if (!current()) return false;
          await adopt(await core.refresh());
          if (!current()) return false;
          if (core.onTunnel) return true;
          final ready = await inputsApplied();
          if (!current()) return false;
          if (ready) {
            await _publishIos(core);
          } else if (await _applyQueued(force: true) is! SetupApplied) {
            return false;
          }
          if (!current()) return false;
          if (ref.read(currentProfileIdProvider) == null &&
              !ref.read(tailscaleSettingProvider).enable) {
            throw MessageException(currentAppLocalizations.iosVpnNeedsProfile);
          }
          final options = await ref.read(iosTunnelOptionsProvider.future);
          if (!current()) return false;
          await adopt(await core.startTunnel(options));
        } else {
          if (interrupt == null) {
            if (core.onTunnel) {
              await ref.read(usageActionProvider.notifier).collectLast();
            }
            if (!current()) return false;
            await core.stopTunnel();
          }
          if (!current()) return false;
          await adopt(await core.refresh());
        }
        return current() && running == (core.running.value != null);
      } catch (error) {
        if (!current()) return false;
        if (!core.onTunnel && core.running.value != null) {
          ref.read(coreActionProvider.notifier)._markStopped(error);
        }
        rethrow;
      } finally {
        if (current()) {
          _observeIos(core);
          request.phase = core.running.value == null
              ? DispatchPhase.stopped
              : DispatchPhase.sent;
          _iosCommand = null;
          intent.show(null);
        }
      }
    });
    intent.show(running);
    return command;
  }

  Future<void> _publishIos(IosCore core) async {
    if (ref.read(isDeveloperBuildProvider)) return;
    switch (globalState.appliedConfig) {
      case AppliedRunning(:final key, :final built):
        final (state, inputs, _) = built.inputs;
        final mesh = inputs.tailscale;
        if (state.profileId == null && !mesh.enable) {
          await core.publish(null, null);
          return;
        }
        final digest = key.digest;
        if (digest == null) throw StateError('Missing accepted profile digest');
        final options = await ref.read(iosTunnelOptionsProvider.future);
        if (!ref.mounted) return;
        final current = ref.read(tailscaleSettingProvider);
        if (current == mesh &&
            ref.read(currentProfileIdProvider) == state.profileId) {
          await core.publish(digest, options);
        }
      case AppliedFallback():
        await core.publish(null, null);
      case AppliedUnknown():
        return;
    }
  }
}
