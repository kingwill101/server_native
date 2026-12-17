import 'dart:async';
import 'dart:io';

import 'package:server_native/server_native.dart';
import 'package:server_testing/server_testing.dart';

/// Adapts a dart:io-style [HttpRequest] handler to server_testing's
/// [RequestHandler] backed by a real [NativeHttpServer].
///
/// Use with `TransportMode.ephemeralServer` so tests exercise the actual
/// Zig transport over sockets. In-memory transport calls [handleRequest]
/// with mock requests and never starts this server.
final class NativeRequestHandler implements RequestHandler {
  NativeRequestHandler(
    this._handler, {
    this.nativeCallback = true,
    this.http2 = false,
  });

  final Future<void> Function(HttpRequest request) _handler;
  final bool nativeCallback;
  final bool http2;

  NativeHttpServer? _server;

  @override
  Future<void> handleRequest(HttpRequest request) => _handler(request);

  @override
  Future<int> startServer({int port = 0}) async {
    final server = await NativeHttpServer.bind(
      InternetAddress.loopbackIPv4,
      port,
      http2: http2,
      http3: false,
      nativeCallback: nativeCallback,
      shared: false,
    );
    _server = server;
    server.listen(_handler);
    return server.port;
  }

  @override
  Future<void> close([bool force = true]) async {
    await _server?.close(force: force);
    _server = null;
  }
}

/// [RequestHandler] backed by `serveNative`, for tests whose subject is
/// the serveNative entry point itself. Uses [TransportMode.ephemeralServer]
/// semantics: a real socket on a reserved loopback port.
final class ServeNativeRequestHandler implements RequestHandler {
  ServeNativeRequestHandler(
    this._handler, {
    this.nativeCallback = false,
    this.http2 = true,
  });

  final Future<void> Function(HttpRequest request) _handler;
  final bool nativeCallback;
  final bool http2;

  Completer<void>? _shutdown;
  Future<void>? _serveFuture;

  @override
  Future<void> handleRequest(HttpRequest request) => _handler(request);

  @override
  Future<int> startServer({int port = 0}) async {
    final shutdown = Completer<void>();
    _shutdown = shutdown;
    final bindPort = port == 0 ? await _reservePort() : port;
    _serveFuture = serveNative(
      _handler,
      host: InternetAddress.loopbackIPv4.address,
      port: bindPort,
      echo: false,
      http2: http2,
      http3: false,
      nativeCallback: nativeCallback,
      shutdownSignal: shutdown.future,
    );
    await _waitUntilConnectable(bindPort);
    return bindPort;
  }

  @override
  Future<void> close([bool force = true]) async {
    final shutdown = _shutdown;
    if (shutdown != null && !shutdown.isCompleted) shutdown.complete();
    await _serveFuture;
    _shutdown = null;
    _serveFuture = null;
  }

  Future<int> _reservePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  Future<void> _waitUntilConnectable(int port) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(milliseconds: 200),
        );
        await socket.close();
        return;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    throw StateError('serveNative did not start listening on port $port');
  }
}
