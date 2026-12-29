import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/channels/ffi_channel.dart';
import 'package:fl_clash/core/api/core_api.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/core/backend.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart';

import 'dial_channel.dart';
import 'frames.dart';
import 'tunnel.dart';

typedef CoreMove = ({String? digest, bool sameCore});
typedef RunningTunnel = ({DateTime since, String? options});

class IosCore extends CoreBackend {
  static const _dnsRetryDelay = Duration(milliseconds: 300);

  final IosTunnel _tunnel;
  final IosFrameChannel _frames;
  final Future<String> Function() _homePath;
  final _queue = SerialTaskScheduler();
  final _changes = StreamController<String?>.broadcast();
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _running = ValueNotifier<RunningTunnel?>(null);
  Future<CoreLifecycleResult>? _closing;
  String? _token;
  bool _idled = false;
  int _revision = 0;
  int _stopRevision = 0;

  @override
  final CoreApi api;

  factory IosCore._create() {
    final frames = IosFrameChannel(
      FfiFrameChannel(library: NativeConcordLibrary.linked),
    );
    return IosCore.scoped(
      tunnel: iosTunnel!,
      frames: frames,
      api: RpcCoreApi(CoreClient(frames)),
    );
  }

  IosCore.scoped({
    required IosTunnel tunnel,
    required IosFrameChannel frames,
    required this.api,
    Future<String> Function()? homePath,
  }) : _tunnel = tunnel,
       _frames = frames,
       _homePath = homePath ?? (() => appPath.homeDirPath) {
    _subscriptions.addAll([
      _tunnel.statuses.listen((status) => _changes.add(status.error)),
      _frames.lost.listen((_) => _changes.add(null)),
      _tunnel.networks.listen((_) => unawaited(_queue.run(_pushDns))),
    ]);
  }

  // A callback is a hint to read the current manager, never a start/stop command.
  Stream<String?> get changes => _changes.stream;
  ValueListenable<RunningTunnel?> get running => _running;
  bool get onTunnel => _frames.onTunnel;
  Future<int?> tunnelMemory() async => onTunnel ? _tunnel.memory() : null;

  int get writeGeneration =>
      _frames.generation ??
      (throw const CoreMethodException(
        code: 'transport_disconnected',
        message: 'Core transport disconnected',
      ));

  @override
  int get lifecycleRevision => _revision;

  Future<T> _run<T>(Future<T> Function() step) {
    if (_closing != null) return Future.error(StateError('Core is closed'));
    return _queue.run(step);
  }

  @override
  Future<CoreLifecycleResult> start() => _open(replace: false);

  @override
  Future<CoreLifecycleResult> restart() => _open(replace: true);

  Future<CoreLifecycleResult> _open({required bool replace}) {
    final revision = ++_revision;
    return _run(() async {
      await _tunnel.watch();
      final move = await _join(replace: replace);
      return CoreLifecycleResult(
        revision: revision,
        outcome: _closing != null || revision != _revision
            ? CoreLifecycleOutcome.superseded
            : move == null
            ? CoreLifecycleOutcome.coalesced
            : CoreLifecycleOutcome.applied,
      );
    });
  }

  Future<CoreMove?> refresh() => _run(_join);

  Future<void> checkVpnAvailability() => _tunnel.checkVpnAvailability();

  Future<void> publish(String? digest, String? options) =>
      _run(() => _tunnel.publish(digest, options));

  Future<CoreMove?> startTunnel(String options) {
    final before = _stopRevision;
    return _run(() async {
      if (before != _stopRevision) return null;
      final active = await _tunnel.isRunning();
      if (before != _stopRevision) return null;
      if (!active) await _tunnel.start(options);
      if (before != _stopRevision) return null;
      return _join();
    });
  }

  // Native arbitrates the intent immediately. Only refresh may switch owners.
  Future<void> stopTunnel() async {
    if (_closing != null) throw StateError('Core is closed');
    _stopRevision++;
    await _tunnel.stop();
  }

  Future<CoreMove?> _join({bool replace = false}) async {
    if (await _tunnel.isRunning()) {
      if (_frames.generation != null && !onTunnel) {
        try {
          await _idleApp();
        } finally {
          _frames.disconnect();
        }
      }
      final session = await _tunnel.session();
      final sameCore = _token == session.token;
      _running.value = (since: session.startedAt, options: session.options);
      if (onTunnel && sameCore && !replace) return null;
      _frames.disconnect();
      final core = await DialedCore.connect(session.path, session.token);
      _frames.connectTunnel(core);
      _token = session.token;
      return (digest: session.digest, sameCore: sameCore);
    }
    _running.value = null;
    _token = null;
    if (!replace && !onTunnel && _frames.generation != null) return null;
    _frames.disconnect();
    await _tunnel.startCore();
    _frames.connectApp();
    if (_idled) {
      try {
        await api.init(home: await _homePath());
        _idled = false;
      } catch (_) {
        _frames.disconnect();
        rethrow;
      }
    }
    await _pushDns();
    return (digest: null, sameCore: false);
  }

  // A configured Core can own a DNS port even without engine.start. The
  // fallback must never replace the accepted profile the extension replays
  // (docs-ai 002).
  Future<void> _idleApp() async {
    _idled = true;
    await api.init(home: join(await _homePath(), 'idle'));
    await api.applyConfig(
      profile: const FallbackProfile('the tunnel runs the profile'),
      selection: const {},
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
  }

  // The host reports a path once, so nothing else repeats a push that failed.
  Future<void> _pushDns({bool retry = true}) async {
    if (_closing != null || _frames.generation == null || onTunnel) return;
    var delivered = false;
    try {
      final servers = await _tunnel.systemDns();
      await api.updateNetwork(dnsServers: servers);
      delivered = servers.isNotEmpty;
    } catch (error) {
      commonPrint.log(
        'Local Core resolvers: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    if (!delivered && retry) {
      Timer(_dnsRetryDelay, () => _queue.run(() => _pushDns(retry: false)));
    }
  }

  @override
  Future<CoreLifecycleResult> close() => _closing ??= _close(++_revision);

  Future<CoreLifecycleResult> _close(int revision) async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await _queue.run(_frames.close);
    await _tunnel.close();
    await _changes.close();
    _running.dispose();
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }
}

final iosBackend = system.isIOS ? IosCore._create() : null;
