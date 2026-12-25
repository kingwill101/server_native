// ignore_for_file: implementation_imports

import 'dart:convert';
import 'dart:io';

import 'package:server_native/src/native/server_native_transport.dart';
import 'package:test/test.dart';

Future<(int status, String body)> _requestText(Uri uri) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(uri);
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    return (res.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  test('serves static response in native direct benchmark mode', () async {
    final proxy = NativeProxyServer.start(
      host: InternetAddress.loopbackIPv4.address,
      port: 0,
      benchmarkMode: benchmarkModeStaticNativeDirect,
    );
    addTearDown(proxy.close);

    final uri = Uri.parse('http://127.0.0.1:${proxy.port}/bench');
    final (status, body) = await _requestText(uri);
    expect(status, HttpStatus.ok);
    expect(jsonDecode(body), <String, Object?>{
      'ok': true,
      'label': 'server_native_direct',
    });
  });

  test(
    'serves server_native_direct-shaped response in benchmark mode',
    () async {
      final proxy = NativeProxyServer.start(
        host: InternetAddress.loopbackIPv4.address,
        port: 0,
        benchmarkMode: benchmarkModeStaticServerNativeDirectShape,
      );
      addTearDown(proxy.close);

      final uri = Uri.parse('http://127.0.0.1:${proxy.port}/bench');
      final (status, body) = await _requestText(uri);
      expect(status, HttpStatus.ok);
      expect(jsonDecode(body), <String, Object?>{
        'ok': true,
        'label': 'server_native_direct',
      });
    },
  );
}
