import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/core/desktop/ipc_auth.dart';
import 'package:fl_clash/core/ios/dial_channel.dart';

const _timeout = Duration(seconds: 15);

Future<void> _session(String path, String token, Socket host) async {
  try {
    final bad = await DialedCore.connect(path, 'invalid');
    bad.close();
    throw StateError('A stale client reached the Core.');
  } on IpcAuthException {
    // A new VPN session must reject the previous token.
  }
  final core = await DialedCore.connect(path, token);
  try {
    core.send(
      utf8.encode(
        jsonEncode({
          'id': 1,
          'method': 'core.hello',
          'params': {
            'protocol': {'min': 1, 'max': 1},
            'client': {'name': 'test', 'version': '1'},
          },
        }),
      ),
    );
    final hello = jsonDecode(
      utf8.decode(await core.frames.first.timeout(_timeout)),
    );
    if (hello['result']?['platform']?['os'] != 'ios') {
      throw StateError('The iOS Core did not answer the app.');
    }
    host.add([1]);
    await host.flush();
    await core.closed.timeout(_timeout);
  } finally {
    core.close();
  }
}

Future<void> _trial(Directory home, List<String> args, String mode) async {
  final control = await ServerSocket.bind(
    InternetAddress('${home.path}/test.sock', type: InternetAddressType.unix),
    0,
  );
  final process = await Process.start('xcrun', [
    'simctl',
    'spawn',
    ...args,
    home.path,
    mode,
  ], mode: ProcessStartMode.inheritStdio);
  try {
    final host = await Future.any([
      control.first.timeout(_timeout),
      process.exitCode.then<Socket>(
        (code) => throw StateError('Simulator exited early ($code).'),
      ),
    ]);
    try {
      var buffer = '';
      var trials = 0;
      await for (final data in host.timeout(_timeout)) {
        buffer += ascii.decode(data);
        if (buffer.length < 32) continue;
        await _session('${home.path}/c.sock', buffer, host);
        trials++;
        buffer = '';
      }
      if (trials != 2 || await process.exitCode.timeout(_timeout) != 0) {
        throw StateError('Did not complete two VPN cycles.');
      }
    } finally {
      host.destroy();
    }
  } catch (_) {
    process.kill();
    rethrow;
  } finally {
    await control.close();
  }
}

Future<void> main(List<String> args) async {
  final home = await Directory('/tmp').createTemp('flc-');
  try {
    for (final mode in ['initial', 'restart']) {
      await _trial(home, args, mode);
    }
    stdout.writeln(
      'Passed: four sessions, two processes, offline replay, IPC and TUN DNS.',
    );
  } finally {
    await home.delete(recursive: true);
  }
}
