import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/exception.dart';
import 'package:fl_clash/core/api/core_api.dart';
import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/desktop/ipc_auth.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/ios/backend.dart';
import 'package:fl_clash/core/ios/dial_channel.dart';
import 'package:fl_clash/core/ios/frames.dart';
import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../helpers/core_mocks.dart';

const _token = '0123456789abcdef0123456789abcdef';

class _AppChannel extends Fake implements SessionFrameChannel {
  final _frames = StreamController<Uint8List>.broadcast();
  final _events = StreamController<ChannelEvent>.broadcast();
  bool connected = false;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  void connect() => connected = true;

  @override
  void disconnect([Object? error]) {
    if (!connected) return;
    connected = false;
    _events.add(ChannelDisconnected(1, error: error));
  }

  @override
  Future<void> close() async {
    await _frames.close();
    await _events.close();
  }
}

/// A Core that listens, as the tunnel's does.
class _TunnelCore {
  final ServerSocket _server;
  final String path;
  final sessions = <Socket>[];

  _TunnelCore._(this._server, this.path) {
    _server.listen((socket) {
      sessions.add(socket);
      final reader = FrameReader();
      final handshake = IpcHandshake(_token);
      socket.listen((data) {
        for (final frame in reader.add(data)) {
          final reply = handshake.receive(frame);
          if (reply == null) continue;
          socket
            ..add([reply.length, 0, 0, 0])
            ..add(reply);
        }
      }, onError: (Object _) {});
    });
  }

  static Future<_TunnelCore> listen(Directory directory) async {
    final path = '${directory.path}/c.sock';
    return _TunnelCore._(
      await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      ),
      path,
    );
  }

  Future<void> close() async {
    for (final session in sessions) {
      session.destroy();
    }
    await _server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/ios_core');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late _TunnelCore tunnelCore;
  late _AppChannel app;
  late IosFrameChannel frames;
  late IosCore core;
  late MockCoreApi api;
  late List<String> calls;
  late bool running;
  Object? options;
  Object? publication;
  String? pathOverride;
  PlatformException? startError;

  setUpAll(() {
    registerFallbackValue(const FallbackProfile(''));
    registerFallbackValue(const CoreOptionsArg(testUrl: ''));
    registerFallbackValue(
      const HostSettings(
        externalController: '',
        secret: '',
        externalControllerCors: ControllerCorsArg(
          allowOrigins: [],
          allowPrivateNetwork: false,
        ),
        hostCredential: '',
      ),
    );
  });

  Future<void> report(String status, [String? error]) =>
      messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('status', {'status': status, 'error': error}),
        ),
        (_) {},
      );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ios');
    tunnelCore = await _TunnelCore.listen(directory);
    calls = [];
    running = false;
    options = null;
    pathOverride = null;
    publication = null;
    startError = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'status':
          return running ? 'connected' : 'disconnected';
        case 'start':
          if (startError case final error?) throw error;
          options = call.arguments;
          running = true;
        case 'stop':
          running = false;
        case 'systemDns':
          return ['192.0.2.1:53'];
        case 'publish':
          publication = call.arguments;
        case 'session':
          return {
            'path': pathOverride ?? tunnelCore.path,
            'token': _token,
            'digest': 'abc',
            'startedAt': 1000,
            'options': options,
          };
        case 'memory':
          return {'footprint': 4096, 'peak': 8192};
      }
      return null;
    });
    api = MockCoreApi();
    when(() => api.init(home: any(named: 'home'))).thenAnswer((
      invocation,
    ) async {
      calls.add('init ${invocation.namedArguments[#home]}');
    });
    when(
      () => api.updateNetwork(dnsServers: any(named: 'dnsServers')),
    ).thenAnswer((_) async {});
    when(
      () => api.applyConfig(
        profile: any(named: 'profile'),
        selection: any(named: 'selection'),
        options: any(named: 'options'),
        host: any(named: 'host'),
        tailscaleInbound: any(named: 'tailscaleInbound'),
      ),
    ).thenAnswer((_) async {
      calls.add('idle on tunnel: ${frames.onTunnel}');
      return const ConfigApplyResult();
    });
    app = _AppChannel();
    frames = IosFrameChannel(app);
    core = IosCore.scoped(
      tunnel: IosTunnel(channel),
      frames: frames,
      api: api,
      homePath: () async => '/home',
    );
  });

  tearDown(() async {
    await core.close();
    await tunnelCore.close();
    messenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('starts on the Core in the app and gives it the resolvers', () async {
    final result = await core.start();

    expect(result.outcome, CoreLifecycleOutcome.applied);
    expect(app.connected, isTrue);
    expect(frames.onTunnel, isFalse);
    verify(() => api.updateNetwork(dnsServers: ['192.0.2.1:53'])).called(1);
    expect(core.running.value, isNull);
  });

  test('reads the resolvers again when the first read has none', () async {
    var reads = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'status' => 'disconnected',
        'systemDns' => ++reads == 1 ? <String>[] : ['192.0.2.2:53'],
        _ => null,
      };
    });

    await core.start();
    await Future<void>.delayed(const Duration(milliseconds: 600));

    verify(() => api.updateNetwork(dnsServers: ['192.0.2.2:53'])).called(1);
    expect(reads, 2);
  });

  test('starts on a tunnel that already runs', () async {
    running = true;
    await core.start();

    expect(frames.onTunnel, isTrue);
    expect(calls, isNot(contains('startCore')));
    expect(
      core.running.value?.since,
      DateTime.fromMillisecondsSinceEpoch(1000),
    );
    expect(await core.startTunnel('{}'), isNull);
  });

  test(
    'moves to the tunnel once the app Core idles outside its home',
    () async {
      await core.start();
      final first = frames.generation;
      calls.clear();

      final move = await core.startTunnel('{}');

      expect(move, (digest: 'abc', sameCore: false));
      expect(
        calls,
        containsAllInOrder([
          'start',
          'init /home/idle',
          'idle on tunnel: false',
          'session',
        ]),
      );
      expect(frames.sendTo([1, 2, 3], first!), isFalse);
      expect(frames.onTunnel, isTrue);
      expect(frames.generation, isNot(first));
      expect(app.connected, isFalse);
    },
  );

  for (final blocked in ['status', 'start']) {
    test('Stop preempts a Start waiting for $blocked', () async {
      await core.start();
      final entered = Completer<void>();
      final release = Completer<void>();
      final commands = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == blocked && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        if (call.method == 'status') return 'disconnected';
        if (call.method == 'start' || call.method == 'stop') {
          commands.add(call.method);
        }
        return null;
      });
      final start = core.startTunnel('{}');
      await entered.future;
      final stop = core.stopTunnel();
      await pumpEventQueue();
      final preempted = commands.contains('stop');
      release.complete();
      await start;
      await stop;
      expect(preempted, isTrue);
      expect(
        commands.where((c) => c == 'start'),
        hasLength(blocked == 'status' ? 0 : 1),
      );
      expect(commands.where((c) => c == 'stop'), hasLength(1));
      expect(app.connected, isTrue);
      expect(core.running.value, isNull);
    });
  }

  test('moves back to the home as the tunnel stops', () async {
    await core.start();
    await core.startTunnel('{}');
    calls.clear();

    await core.stopTunnel();
    expect(await core.refresh(), (digest: null, sameCore: false));

    expect(calls, containsAllInOrder(['stop', 'startCore', 'init /home']));
    expect(app.connected, isTrue);
    await core.stopTunnel();
    expect(await core.refresh(), isNull);
  });

  test('knows the options and the memory of the tunnel it is on', () async {
    await core.start();
    expect(core.running.value?.options, isNull);
    expect(await core.tunnelMemory(), isNull);

    await core.startTunnel('{"mtu":1400}');
    expect(core.running.value?.options, '{"mtu":1400}');
    expect(await core.tunnelMemory(), 4096);

    await core.stopTunnel();
    await core.refresh();
    expect(core.running.value?.options, isNull);
    expect(await core.tunnelMemory(), isNull);
  });

  test('a refused start leaves the app Core and gives its reason', () async {
    await core.start();
    startError = PlatformException(
      code: 'ios_core',
      message: 'permission denied',
    );

    await expectLater(
      core.startTunnel('{}'),
      throwsA(
        isA<Exception>().having((e) => '$e', 'text', 'permission denied'),
      ),
    );
    expect(app.connected, isTrue);
    expect(frames.onTunnel, isFalse);
  });

  test(
    'a simulator start reports the limitation and keeps local testing',
    () async {
      await core.start();
      startError = PlatformException(code: 'vpn_unavailable');
      await expectLater(
        core.startTunnel('{}'),
        throwsA(
          isA<MessageException>().having(
            (error) => error.message,
            'message',
            currentAppLocalizations.iosSimulatorVpnUnavailable,
          ),
        ),
      );
      expect(app.connected, isTrue);
      expect(core.running.value, isNull);
      verifyNever(api.startEngine);
    },
  );

  test('publishes the accepted revision and can invalidate it', () async {
    await core.start();
    await core.publish('abc', '{"mtu":1500}');
    expect(publication, {'digest': 'abc', 'options': '{"mtu":1500}'});
    await core.publish(null, null);
    expect(publication, {'digest': null});
    expect(calls, isNot(contains('start')));
  });

  test(
    'an external start and stop change owners without sending intent',
    () async {
      await core.start();
      final started = core.changes.first;
      running = true;
      await report('connected');
      await started;
      await core.refresh();
      expect(core.onTunnel, isTrue);
      final stopped = core.changes.first;
      running = false;
      await report('disconnected', 'jetsam');
      expect(await stopped, 'jetsam');
      await core.refresh();
      expect(app.connected, isTrue);
      await report('connected');
      expect(await core.refresh(), isNull);
      expect(calls, isNot(contains('start')));
      expect(calls, isNot(contains('stop')));
      verifyNever(api.startEngine);
      verifyNever(api.stopEngine);
    },
  );

  test(
    'a resume observes a missed system stop and never restarts it',
    () async {
      running = true;
      await core.start();
      running = false;
      await core.refresh();
      expect(core.running.value, isNull);
      expect(app.connected, isTrue);
      await core.restart();
      expect(calls, isNot(contains('start')));
    },
  );

  test('a lost app session retires its requests before reconnect', () async {
    await core.start();
    final first = core.writeGeneration;
    final events = <ChannelEvent>[];
    final sub = frames.events.listen(events.add);
    addTearDown(sub.cancel);
    final lost = <String?>[];
    final changes = core.changes.listen(lost.add);
    addTearDown(changes.cancel);
    app.disconnect('session lost');
    await pumpEventQueue();
    expect(frames.generation, isNull);
    expect(lost, hasLength(1));
    final event = events.whereType<ChannelDisconnected>().single;
    expect(event.generation, first);
    expect(event.error, 'session lost');
    expect(await core.refresh(), (digest: null, sameCore: false));
    expect(core.writeGeneration, isNot(first));
    expect(frames.sendTo([1], first), isFalse);
    expect(app.connected, isTrue);
  });

  test('a lost socket rejoins the same VPN with a fresh transport', () async {
    await core.start();
    await core.startTunnel('{}');
    final first = frames.generation;
    final change = core.changes.first;
    tunnelCore.sessions.last.destroy();
    await change;
    expect(await core.refresh(), (digest: 'abc', sameCore: true));
    expect(frames.onTunnel, isTrue);
    expect(frames.generation, isNot(first));
  });

  test('an unreachable control socket does not tear down the VPN', () async {
    await core.start();
    pathOverride = '${directory.path}/gone.sock';
    await expectLater(core.startTunnel('{}'), throwsA(isA<SocketException>()));
    expect(running, isTrue);
    expect(
      core.running.value?.since,
      DateTime.fromMillisecondsSinceEpoch(1000),
    );
    expect(app.connected, isFalse);
    expect(calls, isNot(contains('stop')));
    pathOverride = null;
    await core.refresh();
    expect(core.onTunnel, isTrue);
  });

  test(
    'closing the app leaves a running extension alone and is terminal',
    () async {
      running = true;
      await core.start();
      final closed = core.close();
      expect(core.close(), same(closed));
      await closed;
      expect(running, isTrue);
      expect(calls, isNot(contains('stop')));
      await expectLater(core.refresh(), throwsStateError);
      await expectLater(core.startTunnel('{}'), throwsStateError);
      await expectLater(core.restart(), throwsStateError);
    },
  );
}
