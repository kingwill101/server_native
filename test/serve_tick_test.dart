@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// End-to-end coverage for the synchronous tick drain, the only
/// HTTP/1.1 direct serving path. The server runs in a fixture
/// subprocess (test/fixtures/tick_server.dart).
void main() {
  late Process process;
  late int port;

  setUpAll(() async {
    process = await Process.start(
      Platform.resolvedExecutable,
      const ['run', 'test/fixtures/tick_server.dart'],
      // The former SERVER_NATIVE_TICK opt-out env var is ignored;
      // setting it to '0' proves there is no queued fallback anymore.
      environment: const {'SERVER_NATIVE_TICK': '0'},
      workingDirectory: Directory.current.path,
    );
    addTearDown(() async {
      process.kill(ProcessSignal.sigterm);
      await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return process.exitCode;
        },
      );
    });
    final stderr = process.stderr.transform(utf8.decoder).join();
    const prefix = 'Server listening on http://127.0.0.1:';
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((line) => line.startsWith(prefix), orElse: () => '')
        .timeout(const Duration(seconds: 60));
    if (line.isEmpty) {
      throw StateError('Tick fixture failed to start: ${await stderr}');
    }
    port = int.parse(line.substring(prefix.length).split(' ').first);
  });

  Future<_BufferedSocket> connect() async {
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    return _BufferedSocket(socket);
  }

  test(
    'GET keep-alive reuse with reflected method/path/query/headers',
    () async {
      final socket = await connect();
      socket.write(
        'GET /hello?a=1&b=2 HTTP/1.1\r\nHost: example.test\r\n'
        'X-Custom: yes\r\n\r\n',
      );
      final first = await socket.readResponse();
      expect(first.head, startsWith('HTTP/1.1 200 OK'));
      expect(first.head.toLowerCase(), contains('connection: keep-alive'));
      expect(
        utf8.decode(first.body),
        'GET /hello?a=1&b=2 host=example.test custom=yes',
      );

      socket.write('GET /again HTTP/1.1\r\nHost: example.test\r\n\r\n');
      final second = await socket.readResponse();
      expect(second.head, startsWith('HTTP/1.1 200 OK'));
      expect(utf8.decode(second.body), contains('GET /again'));
    },
  );

  test('HEAD carries content-length but no body', () async {
    final socket = await connect();
    socket.write('HEAD /hello HTTP/1.1\r\nHost: x\r\n\r\n');
    final head = await socket.readResponse(headRequest: true);
    expect(head.head, startsWith('HTTP/1.1 200 OK'));
    expect(head.head.toLowerCase(), contains('content-length:'));

    socket.write('GET /after HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    final after = await socket.readResponse();
    expect(after.head, startsWith('HTTP/1.1 200 OK'));
    expect(utf8.decode(after.body), contains('GET /after'));
  });

  test('POST body reaches the handler whole and echoes back', () async {
    final socket = await connect();
    socket.write(
      'POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n'
      'Connection: close\r\n\r\nhello tick!',
    );
    final response = await socket.readResponse();
    expect(response.head, startsWith('HTTP/1.1 200 OK'));
    expect(utf8.decode(response.body), 'hello tick!');
  });

  test('HTTP/1.0 closes after the response', () async {
    final socket = await connect();
    socket.write('GET /old HTTP/1.0\r\n\r\n');
    final response = await socket.readResponse();
    expect(response.head.toLowerCase(), contains('connection: close'));
    expect(utf8.decode(response.body), contains('GET /old'));
    expect(await socket.readToEof(), isEmpty);
  });

  test('custom status and handler error map to wire responses', () async {
    final socket = await connect();
    socket.write('GET /status/418 HTTP/1.1\r\nHost: x\r\n\r\n');
    final custom = await socket.readResponse();
    expect(custom.head, startsWith('HTTP/1.1 418 Response'));
    expect(utf8.decode(custom.body), 'status 418');

    socket.write('GET /boom HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    final error = await socket.readResponse();
    expect(error.head, startsWith('HTTP/1.1 500 Internal Server Error'));
  });

  test('early dispatch responds before body completes, then discards', () async {
    final socket = await connect();
    socket.write(
      'POST /firstchunk HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello',
    );
    final early = await socket.readResponse();
    expect(early.head, startsWith('HTTP/1.1 200 OK'));
    expect(utf8.decode(early.body), 'first:hello');

    socket.write(' world');
    socket.write('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    final next = await socket.readResponse();
    expect(next.head, startsWith('HTTP/1.1 200 OK'));
    expect(utf8.decode(next.body), contains('GET /hello'));
  });

  test('chunked request body echoes decoded', () async {
    final socket = await connect();
    // Split writes force the streamed chunk decoder (not the inline
    // whole-body path): headers + first chunk, pause, then the rest.
    socket.write(
      'POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n'
      'Connection: close\r\n\r\n5\r\nhello\r\n',
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    socket.write('6\r\n world\r\n0\r\n\r\n');
    final response = await socket.readResponse();
    expect(response.head, startsWith('HTTP/1.1 200 OK'));
    expect(utf8.decode(response.body), 'hello world');
  });

  test('malformed head gets 400 and closes', () async {
    final socket = await connect();
    socket.write('garbage without colons\r\n\r\n');
    final response = await socket.readResponse();
    expect(response.head, startsWith('HTTP/1.1 400'));
    expect(await socket.readToEof(), isEmpty);
  });

  test(
    'streaming response echoes request chunks before body completes',
    () async {
      final socket = await connect();
      socket.write(
        'POST /stream-echo HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello',
      );
      final first = utf8.decode(await socket.readUntil('hello'));
      expect(first, contains('transfer-encoding: chunked'));
      expect(first, contains('5\r\nhello'));

      socket.write(' world');
      final rest = utf8.decode(await socket.readUntil('0\r\n\r\n'));
      expect(rest, contains(' world'));

      socket.write(
        'GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
      );
      final next = await socket.readResponse();
      expect(next.head, startsWith('HTTP/1.1 200 OK'));
      expect(utf8.decode(next.body), contains('GET /hello'));
    },
  );

  test('SERVER_NATIVE_TICK=0 is ignored (no queued fallback)', () async {
    // setUpAll already launches the fixture with SERVER_NATIVE_TICK=0
    // and every test above passes through the tick drain, which is
    // the assertion: the env var no longer selects a queued path.
    final socket = await connect();
    socket.write('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    final response = await socket.readResponse();
    expect(response.head, startsWith('HTTP/1.1 200 OK'));
  });

  test('concurrent slow handlers all complete', () async {
    final futures = <Future<void>>[
      for (var i = 0; i < 8; i++)
        () async {
          final socket = await connect();
          socket.write(
            'GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
          );
          final response = await socket.readResponse();
          expect(response.head, startsWith('HTTP/1.1 200 OK'));
          expect(utf8.decode(response.body), contains('GET /slow'));
        }(),
    ];
    await Future.wait(futures);
  });
}

/// Single-subscription buffered reader over a raw socket.
final class _BufferedSocket {
  _BufferedSocket(Socket socket) : _socket = socket {
    socket.listen(
      (chunk) {
        _bytes.addAll(chunk);
        _wake();
      },
      onDone: () {
        _closed = true;
        _wake();
      },
      onError: (Object error, StackTrace _) {
        _error = error;
        _wake();
      },
    );
  }

  final Socket _socket;
  final List<int> _bytes = <int>[];
  int _consumed = 0;
  Completer<void>? _waiter;
  Object? _error;
  bool _closed = false;

  void write(String data) => _socket.write(data);

  void destroy() => _socket.destroy();

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  Future<void> _waitMore() async {
    if (_error != null) throw _error!;
    if (_closed) return;
    await (_waiter ??= Completer<void>()).future;
    if (_error != null) throw _error!;
  }

  Future<int> _indexOfHeaderEnd() async {
    while (true) {
      for (var i = _consumed; i + 3 < _bytes.length; i++) {
        if (_bytes[i] == 13 &&
            _bytes[i + 1] == 10 &&
            _bytes[i + 2] == 13 &&
            _bytes[i + 3] == 10) {
          return i;
        }
      }
      if (_closed) {
        throw StateError('socket closed before response headers');
      }
      await _waitMore();
    }
  }

  Future<({String head, List<int> body})> readResponse({
    bool headRequest = false,
  }) async {
    final headerEnd = await _indexOfHeaderEnd();
    final head = utf8.decode(_bytes.sublist(_consumed, headerEnd));
    var contentLength = 0;
    for (final line in head.split('\r\n').skip(1)) {
      if (line.toLowerCase().startsWith('content-length:')) {
        contentLength = int.parse(line.split(':').skip(1).join(':').trim());
      }
    }
    final bodyStart = headerEnd + 4;
    final bodyLength = headRequest ? 0 : contentLength;
    while (_bytes.length < bodyStart + bodyLength) {
      if (_closed) {
        throw StateError('socket closed before response body');
      }
      await _waitMore();
    }
    final body = _bytes.sublist(bodyStart, bodyStart + bodyLength);
    _consumed = bodyStart + bodyLength;
    return (head: head, body: body);
  }

  /// Consumes and returns bytes through the first occurrence of
  /// [needle] (for chunked-stream assertions where content-length
  /// framing does not apply).
  Future<List<int>> readUntil(String needle) async {
    final needleBytes = utf8.encode(needle);
    while (true) {
      final end = _indexOfBytes(needleBytes);
      if (end >= 0) {
        final through = end + needleBytes.length;
        final out = _bytes.sublist(_consumed, through);
        _consumed = through;
        return out;
      }
      if (_closed) throw StateError('socket closed before "$needle"');
      await _waitMore();
    }
  }

  int _indexOfBytes(List<int> needle) {
    outer:
    for (var i = _consumed; i + needle.length <= _bytes.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (_bytes[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }

  Future<List<int>> readToEof() async {
    while (!_closed) {
      await _waitMore();
    }
    final rest = _bytes.sublist(_consumed);
    _consumed = _bytes.length;
    return rest;
  }
}
