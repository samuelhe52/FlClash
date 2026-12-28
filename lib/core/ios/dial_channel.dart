import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/core/desktop/ipc_auth.dart';

const _headerLength = 4;
const _handshakeTimeout = Duration(seconds: 10);

final class FrameReader {
  final _header = ByteData(_headerLength);
  int _headerBytes = 0;
  final _body = BytesBuilder(copy: false);

  Iterable<Uint8List> add(Uint8List data) sync* {
    var offset = 0;
    while (offset < data.length) {
      if (_headerBytes < _headerLength) {
        final count = (_headerLength - _headerBytes).clamp(
          0,
          data.length - offset,
        );
        _header.buffer.asUint8List().setRange(
          _headerBytes,
          _headerBytes + count,
          data,
          offset,
        );
        _headerBytes += count;
        offset += count;
        if (_headerBytes != _headerLength) return;
      }
      final length = _header.getUint32(0, Endian.little);
      if (length > 1 << 30) throw const FormatException('Core reply too large');
      final missing = length - _body.length;
      if (data.length - offset < missing) {
        _body.add(Uint8List.sublistView(data, offset));
        return;
      }
      final part = Uint8List.sublistView(data, offset, offset + missing);
      offset += missing;
      _headerBytes = 0;
      if (_body.isEmpty) {
        yield part;
      } else {
        _body.add(part);
        yield _body.takeBytes();
      }
    }
  }
}

final class DialedCore {
  final Socket _socket;
  final _frames = StreamController<Uint8List>();
  final _closed = Completer<Object?>();

  DialedCore._(this._socket);

  Stream<Uint8List> get frames => _frames.stream;

  /// Completes with the error that ended the connection, if one did.
  Future<Object?> get closed => _closed.future;

  static Future<DialedCore> connect(String path, String token) async {
    final socket = await Socket.connect(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
      timeout: _handshakeTimeout,
    );
    final core = DialedCore._(socket);
    try {
      await core._authenticate(IpcDialHandshake(token));
    } catch (_) {
      socket.destroy();
      rethrow;
    }
    return core;
  }

  Future<void> _authenticate(IpcDialHandshake handshake) {
    final reader = FrameReader();
    final proven = Completer<void>();
    void end([Object? error]) {
      if (!proven.isCompleted) {
        proven.completeError(
          error ?? const IpcAuthException('the peer left the handshake'),
        );
      }
      if (!_closed.isCompleted) {
        _closed.complete(error);
        unawaited(_frames.close());
      }
    }

    _socket.listen(
      (data) {
        if (_closed.isCompleted) return;
        try {
          for (final frame in reader.add(data)) {
            if (proven.isCompleted) {
              _frames.add(frame);
            } else {
              send(handshake.answer(frame));
              proven.complete();
            }
          }
        } catch (error) {
          end(error);
          _socket.destroy();
        }
      },
      onError: end,
      onDone: end,
    );
    unawaited(_socket.done.then<void>((_) {}, onError: end));
    send(handshake.nonce);
    return proven.future.timeout(_handshakeTimeout);
  }

  void send(List<int> frame) {
    final header = ByteData(_headerLength)
      ..setUint32(0, frame.length, Endian.little);
    _socket
      ..add(header.buffer.asUint8List())
      ..add(frame);
  }

  void close() => _socket.destroy();
}
