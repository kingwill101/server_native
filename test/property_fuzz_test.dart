import 'dart:convert';
import 'dart:io';

import 'package:property_testing/property_testing.dart';
import 'package:server_native/server_native.dart';
import 'package:server_testing/server_testing.dart';

import 'support/native_request_handler.dart';

Future<void> _handler(HttpRequest request) async {
  final response = request.response;
  if (request.uri.path == '/ping') {
    response.write('ok');
  } else {
    response.statusCode = HttpStatus.notFound;
    response.write('missing');
  }
  await response.close();
}

Future<void> _probe(int port) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port/ping'),
    );
    final response = await request.close().timeout(const Duration(seconds: 5));
    final body = await utf8Body(response);
    expect(response.statusCode, HttpStatus.ok, reason: 'probe body: $body');
    expect(body, 'ok');
  } finally {
    client.close(force: true);
  }
}

Future<String> utf8Body(HttpClientResponse response) =>
    response.transform(utf8.decoder).join();

Future<void> _sendGarbage(int port, List<int> bytes) async {
  Socket? socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: const Duration(seconds: 5),
    );
    if (bytes.isNotEmpty) socket.add(bytes);
    await socket.flush().timeout(const Duration(seconds: 5));
  } catch (_) {
    // Garbage may make the server close the connection; that is fine.
  } finally {
    socket?.destroy();
  }
}

enum _Cmd { probe, garbage, abruptClose }

void main() {
  for (final nativeCallback in <bool>[true, false]) {
    final mode = nativeCallback ? 'direct' : 'bridge';
    group('chaos fuzz ($mode)', () {
      late NativeHttpServer server;
      late int port;

      setUpAll(() async {
        server = await NativeHttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
          http3: false,
          nativeCallback: nativeCallback,
          shared: false,
        );
        server.listen(_handler);
        port = server.port;
      });

      tearDownAll(() async {
        await server.close(force: true);
      });

      test('server survives malformed byte spray', () async {
        final runner = PropertyTestRunner<List<int>>(
          Chaos.bytes(minLength: 0, maxLength: 2048),
          (bytes) async {
            await _sendGarbage(port, bytes);
            await _probe(port);
          },
          PropertyConfig(
            numTests: 40,
            seed: 1234,
            timeout: const Duration(seconds: 15),
          ),
        );

        final result = await runner.run();
        expect(result.success, isTrue, reason: result.report);
      });

      test('server survives command sequences', () async {
        final runner = PropertyTestRunner<List<_Cmd>>(
          Gen.oneOf(_Cmd.values).list(minLength: 1, maxLength: 12),
          (commands) async {
            for (var i = 0; i < commands.length; i++) {
              switch (commands[i]) {
                case _Cmd.probe:
                  await _probe(port);
                case _Cmd.garbage:
                  await _sendGarbage(
                    port,
                    List<int>.generate(16 + i, (j) => (i * 31 + j * 7) % 256),
                  );
                case _Cmd.abruptClose:
                  final socket = await Socket.connect(
                    InternetAddress.loopbackIPv4,
                    port,
                    timeout: const Duration(seconds: 5),
                  );
                  socket.destroy();
              }
            }
            await _probe(port);
          },
          PropertyConfig(
            numTests: 30,
            seed: 99,
            timeout: const Duration(seconds: 20),
          ),
        );

        final result = await runner.run();
        expect(result.success, isTrue, reason: result.report);
      });
    });
  }

  test('generated paths never produce 5xx (direct, ephemeral)', () async {
    final client = TestClient(
      NativeRequestHandler(_handler),
      mode: TransportMode.ephemeralServer,
    );
    addTearDown(client.close);

    final paths = Gen.oneOf(<String>[
      '/ping',
      '/missing',
      '/ping?x=1',
      '/deeply/nested/path',
      '/',
    ]);
    final runner = PropertyTestRunner<String>(
      paths,
      (path) async {
        final response = await client.get(path);
        expect(
          response.statusCode,
          lessThan(500),
          reason:
              'path=$path status=${response.statusCode} body=${response.body}',
        );
      },
      PropertyConfig(
        numTests: 60,
        seed: 7,
        timeout: const Duration(seconds: 10),
      ),
    );

    final result = await runner.run();
    expect(result.success, isTrue, reason: result.report);
  });
}
