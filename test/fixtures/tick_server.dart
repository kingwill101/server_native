import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:server_native/server_native.dart';

/// Fixture for serve_tick_test.dart: runs serveNativeDirect on the
/// tick drain (the only HTTP/1.1 direct path) and prints
/// `READY <port>`.
Future<void> main() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();

  final shutdown = Completer<void>();
  unawaited(
    serveNativeDirect(
      (request) async {
        final path = request.path;
        if (path == '/echo') {
          final builder = BytesBuilder(copy: false);
          await for (final chunk in request.body) {
            builder.add(chunk);
          }
          return NativeDirectResponse.bytes(bodyBytes: builder.takeBytes());
        }
        if (path == '/firstchunk') {
          final first = await request.body.first;
          return NativeDirectResponse.bytes(
            bodyBytes: utf8.encode('first:${utf8.decode(first)}'),
          );
        }
        if (path == '/stream-echo') {
          return NativeDirectResponse.stream(body: request.body);
        }
        if (path == '/slow') {
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
        if (path.startsWith('/status/')) {
          final status = int.parse(path.substring('/status/'.length));
          return NativeDirectResponse.bytes(
            status: status,
            bodyBytes: utf8.encode('status $status'),
          );
        }
        if (path == '/boom') {
          throw StateError('tick fixture boom');
        }
        final summary =
            '${request.method} ${request.path}?${request.query} '
            'host=${request.header('host')} '
            'custom=${request.header('x-custom')}';
        return NativeDirectResponse.bytes(
          headers: const <MapEntry<String, String>>[
            MapEntry('content-type', 'text/plain'),
          ],
          bodyBytes: utf8.encode(summary),
        );
      },
      host: '127.0.0.1',
      port: port,
      shutdownSignal: shutdown.future,
    ),
  );
  stdout.writeln('READY $port');
  await stdout.flush();
}
