import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'backend_selection.dart';
import 'transport.dart';
import 'transport_config.dart';

export 'transport.dart'
    show
        benchmarkModeNone,
        benchmarkModeStaticNativeDirect,
        benchmarkModeStaticServerNativeDirectShape,
        benchmarkModeStaticRoutedFfiDirectShape,
        NativeDirectRequestCallback,
        NativeDirectRequestFrame,
        TickBits,
        TickExchangeView,
        TickHeaderSlot,
        TickMethod;

/// Returns the ABI version for the selected native transport asset.
int transportAbiVersion() => selectedTransportBackend().abiVersion;

/// Backend-independent handle to a running native proxy server.
final class NativeProxyServer {
  NativeProxyServer._(this._transport);
  final NativeTransport _transport;
  int get port => _transport.port;
  bool get isClosed => _transport.closed;

  static NativeProxyServer start({
    required String host,
    required int port,
    int backlog = 0,
    bool v6Only = false,
    bool shared = false,
    bool requestClientCertificate = false,
    bool enableHttp2 = true,
    bool enableHttp3 = false,
    String? tlsCertPath,
    String? tlsKeyPath,
    String? tlsCertPassword,
    int benchmarkMode = benchmarkModeNone,
    NativeDirectRequestCallback? directRequestCallback,
  }) {
    final config = NativeTransportConfig(
      host: host,
      port: port,
      backlog: backlog,
      v6Only: v6Only,
      shared: shared,
      requestClientCertificate: requestClientCertificate,
      enableHttp2: enableHttp2,
      enableHttp3: enableHttp3,
      tlsCertPath: tlsCertPath,
      tlsKeyPath: tlsKeyPath,
      tlsCertPassword: tlsCertPassword,
      benchmarkMode: benchmarkMode,
      directRequestCallback: directRequestCallback,
    );
    return NativeProxyServer._(selectedTransportBackend().start(config));
  }

  void close() => _transport.close();
  Future<void> closeHttp() => _transport.closeHttp();

  Future<void> closeAsync({bool force = false}) =>
      _transport.closeAsync(force: force);
  Future<void> waitForDirectRequestFrame() =>
      _transport.waitForDirectRequestFrame();
  bool pushDirectResponseFrame(int requestId, Uint8List payload) =>
      _transport.pushDirectResponseFrame(requestId, payload);
  Future<bool> pushDirectResponseFrameAsync(int requestId, Uint8List payload) =>
      _transport.pushDirectResponseFrameAsync(requestId, payload);
  void consumeDirectRequestBytes(int requestId, int count) =>
      _transport.consumeDirectRequestBytes(requestId, count);
  bool completeDirectRequest(int requestId, Uint8List payload) =>
      pushDirectResponseFrame(requestId, payload);
  NativeDirectRequestFrame? pollDirectRequestFrame({int timeoutMs = 50}) =>
      _transport.pollDirectRequestFrame(timeoutMs: timeoutMs);
  bool get tickSupported => _transport.tickSupported;
  ffi.Pointer<ffi.Void> createTickReactor() => _transport.createTickReactor();
  set tickWakeupHandler(void Function()? handler) =>
      _transport.tickWakeupHandler = handler;
  ({int count, bool pending}) tickReactor(
    ffi.Pointer<ffi.Void> reactor, {
    required int waitUs,
    required int maxViews,
  }) => _transport.tickReactor(reactor, waitUs: waitUs, maxViews: maxViews);
  ffi.Pointer<TickExchangeView> tickViewAt(int index) =>
      _transport.tickViewAt(index);
  void armTickReactor(ffi.Pointer<ffi.Void> reactor) =>
      _transport.armTickReactor(reactor);
  int readTickChunk(
    ffi.Pointer<TickExchangeView> view,
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> outPtr,
    ffi.Pointer<ffi.UintPtr> outLen,
  ) => _transport.readTickChunk(view, outPtr, outLen);
  void respondTickReactor(
    ffi.Pointer<TickExchangeView> view,
    Uint8List wire,
    bool closeAfter,
  ) => _transport.respondTickReactor(view, wire, closeAfter);
  void respondTickStart(
    ffi.Pointer<TickExchangeView> view,
    Uint8List head,
    bool closeAfter, {
    required bool chunked,
    bool detach = false,
  }) => _transport.respondTickStart(
    view,
    head,
    closeAfter,
    chunked: chunked,
    detach: detach,
  );
  void respondTickChunk(ffi.Pointer<TickExchangeView> view, Uint8List chunk) =>
      _transport.respondTickChunk(view, chunk);
  void respondTickEnd(ffi.Pointer<TickExchangeView> view) =>
      _transport.respondTickEnd(view);
  void abortTick(ffi.Pointer<TickExchangeView> view) =>
      _transport.abortTick(view);
  void destroyTickReactor(ffi.Pointer<ffi.Void> reactor) =>
      _transport.destroyTickReactor(reactor);
}
