import 'dart:convert';
import 'dart:io';

import 'package:server_testing/server_testing.dart';

import 'support/native_request_handler.dart';

Future<void> _jsonHandler(HttpRequest request) async {
  final response = request.response;
  if (request.uri.path == '/user') {
    response.headers.contentType = ContentType.json;
    response.write(
      jsonEncode(<String, Object?>{
        'id': 7,
        'name': 'Ada',
        'tags': <String>['a', 'b'],
      }),
    );
  } else if (request.uri.path == '/echo' && request.method == 'POST') {
    final body = await utf8.decoder.bind(request).join();
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(<String, Object?>{'echo': body}));
  } else {
    response.statusCode = HttpStatus.notFound;
    response.write('missing');
  }
  await response.close();
}

void main() {
  group('NativeRequestHandler (ephemeralServer)', () {
    for (final nativeCallback in <bool>[true, false]) {
      test('serves JSON over ${nativeCallback ? 'direct' : 'bridge'}', () async {
        final client = TestClient(
          NativeRequestHandler(_jsonHandler, nativeCallback: nativeCallback),
          mode: TransportMode.ephemeralServer,
        );
        addTearDown(client.close);

        final response = await client.get('/user');
        response
          ..assertStatus(HttpStatus.ok)
          ..assertJson(
            (json) => json
              ..has('id')
              ..where('id', 7)
              ..where('name', 'Ada')
              ..where('tags.0', 'a'),
          );

        final echoed = await client.postJson('/echo', {'hello': 'world'});
        echoed
          ..assertStatus(HttpStatus.ok)
          ..assertJsonContains(<String, Object?>{'echo': '{"hello":"world"}'});

        final missing = await client.get('/missing');
        missing.assertStatus(HttpStatus.notFound);
      });
    }
  });

  test('NativeRequestHandler dispatches in-memory requests', () async {
    final client = TestClient(NativeRequestHandler(_jsonHandler));
    addTearDown(client.close);

    final response = await client.get('/user');
    response
      ..assertStatus(HttpStatus.ok)
      ..assertJson((json) => json.where('name', 'Ada'));
  });
}
