import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../zig_ffi.g.dart' as zig;
import 'transport.dart';
import 'transport_config.dart';

bool _apiInitialized = false;

final class ZigTransportBackend implements NativeTransportBackend {
  const ZigTransportBackend();

  @override
  int get abiVersion => zig.server_native_zig_transport_version();

  @override
  NativeTransport start(NativeTransportConfig config) {
    if (!_apiInitialized) {
      final result = zig.server_native_dart_api_initialize(
        ffi.NativeApi.initializeApiDLData,
      );
      if (result != 0) {
        throw StateError(
          'Failed to initialize the Zig Dart API-DL bridge: $result',
        );
      }
      _apiInitialized = true;
    }
    if (config.directRequestCallback != null) {
      throw UnsupportedError(
        'Zig backend uses the Dart API-DL queue and does not support '
        'NativeDirectRequestCallback yet.',
      );
    }
    final (handle, port) = config.startNative(
      (config, port) =>
          zig.server_native_zig_start_proxy_server(config.cast(), port),
    );
    return _ZigTransport(handle, port);
  }
}

final class _ZigTransport extends NativeTransport {
  _ZigTransport(super.handle, super.port) {
    _eventPort.listen((_) {
      if (!_requestReady.isCompleted) _requestReady.complete();
    });
    zig.server_native_zig_set_event_port(
      handle,
      _eventPort.sendPort.nativePort,
    );
  }

  final ReceivePort _eventPort = ReceivePort();
  Completer<void> _requestReady = Completer<void>();
  Future<void>? _closeFuture;
  ffi.Pointer<ffi.Void> _reactor = ffi.nullptr;
  ReceivePort? _tickWakePort;
  void Function()? _tickWakeupHandler;
  // Reusable tick out-params (grown on demand, freed with the reactor).
  ffi.Pointer<ffi.Pointer<zig.abi_tick_ExchangeView>>? _tickOut;
  int _tickOutCap = 0;
  final List<ffi.Pointer<TickExchangeView>> _tickViews = [];
  ffi.Pointer<ffi.Uint32>? _tickCount;
  ffi.Pointer<ffi.Uint8>? _tickPending;

  @override
  Future<void> waitForDirectRequestFrame() async {
    if (closed) return;
    final ready = _requestReady;
    await ready.future;
    if (identical(_requestReady, ready)) _requestReady = Completer<void>();
  }

  @override
  Future<void> closeHttp() async {
    if (!closed) zig.server_native_zig_close_http(handle);
  }

  @override
  Future<void> closeAsync({bool force = false}) =>
      _closeFuture ??= _closeAsync(force: force);

  Future<void> _closeAsync({required bool force}) async {
    if (closed) return;
    if (!force) {
      zig.server_native_zig_begin_shutdown(handle);
      while (!zig.server_native_zig_shutdown_done(handle)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    closed = true;
    _detachPort();
    final address = handle.address;
    // Only the address crosses isolates. No Dart code accesses the handle after
    // this point; stop joins native threads before freeing native ownership.
    await Isolate.run(() => _stopProxy(address));
  }

  void _detachPort() {
    zig.server_native_zig_set_event_port(handle, 0);
    _destroyReactor();
    _eventPort.close();
    if (!_requestReady.isCompleted) _requestReady.complete();
  }

  void _destroyReactor() {
    final reactor = _reactor;
    if (reactor != ffi.nullptr) {
      _reactor = ffi.nullptr;
      zig.server_native_zig_reactor_destroy(reactor);
    }
    _tickWakePort?.close();
    _tickWakePort = null;
    _tickWakeupHandler = null;
    if (_tickOut != null) calloc.free(_tickOut!);
    _tickOut = null;
    _tickOutCap = 0;
    if (_tickCount != null) calloc.free(_tickCount!);
    _tickCount = null;
    if (_tickPending != null) calloc.free(_tickPending!);
    _tickPending = null;
  }

  @override
  void close() {
    if (closed || _closeFuture != null) return;
    closed = true;
    zig.server_native_zig_set_event_port(handle, 0);
    _destroyReactor();
    zig.server_native_zig_stop_proxy_server(handle);
    _eventPort.close();
    if (!_requestReady.isCompleted) _requestReady.complete();
  }

  @override
  Future<bool> pushDirectResponseFrameAsync(
    int requestId,
    Uint8List payload,
  ) async {
    if (closed) return false;
    final pointer = calloc<ffi.Uint8>(payload.length);
    try {
      pointer.asTypedList(payload.length).setAll(0, payload);
      while (!closed) {
        // Capture readiness before checking capacity to avoid a lost wakeup.
        final ready = _requestReady;
        final result = zig.server_native_zig_try_push_response(
          handle,
          requestId,
          pointer,
          payload.length,
        );
        if (result != 2) return result == 1;
        await ready.future;
        if (identical(_requestReady, ready)) _requestReady = Completer<void>();
      }
      return false;
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  void consumeDirectRequestBytes(int requestId, int count) {
    if (!closed) {
      zig.server_native_zig_consume_request(handle, requestId, count);
    }
  }

  @override
  int pushFrame(int requestId, ffi.Pointer<ffi.Uint8> payload, int length) =>
      zig.server_native_zig_push_direct_response_frame(
        handle,
        requestId,
        payload,
        length,
      );

  @override
  int pollFrame(
    int timeoutMs,
    ffi.Pointer<ffi.Uint64> requestId,
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> payload,
    ffi.Pointer<ffi.Uint64> length,
  ) => zig.server_native_zig_poll_direct_request_frame(
    handle,
    timeoutMs,
    requestId,
    payload,
    length,
  );

  @override
  void freePayload(ffi.Pointer<ffi.Uint8> payload, int length) =>
      zig.server_native_zig_free_direct_request_payload(payload, length);

  @override
  bool get tickSupported => true;

  @override
  set tickWakeupHandler(void Function()? handler) {
    _tickWakeupHandler = handler;
  }

  @override
  ffi.Pointer<ffi.Void> createTickReactor() {
    if (_reactor != ffi.nullptr) {
      throw StateError('tick reactor already created for this transport');
    }
    final wakePort = _tickWakePort ??= ReceivePort()
      ..listen((_) => _tickWakeupHandler?.call());
    final reactor = zig.server_native_zig_reactor_create(
      handle,
      wakePort.sendPort.nativePort,
    );
    if (reactor == ffi.nullptr) {
      throw StateError('failed to create tick reactor');
    }
    _reactor = reactor;
    return reactor;
  }

  @override
  ({List<ffi.Pointer<TickExchangeView>> views, bool pending}) tickReactor(
    ffi.Pointer<ffi.Void> reactor, {
    required int waitUs,
    required int maxViews,
  }) {
    final out = _tickOut;
    if (out == null || _tickOutCap < maxViews) {
      if (out != null) calloc.free(out);
      _tickOut = calloc<ffi.Pointer<zig.abi_tick_ExchangeView>>(maxViews);
      _tickOutCap = maxViews;
    }
    final count = _tickCount ??= calloc<ffi.Uint32>();
    final pending = _tickPending ??= calloc<ffi.Uint8>();
    zig.server_native_zig_reactor_tick(
      reactor,
      waitUs,
      _tickOut!,
      maxViews,
      count,
      pending,
    );
    // Reused across ticks: callers consume views synchronously before
    // the next tick and retain only the pointers, never the list.
    final views = _tickViews..clear();
    for (var i = 0; i < count.value; i++) {
      views.add(_tickOut![i].cast<TickExchangeView>());
    }
    return (views: views, pending: pending.value != 0);
  }

  @override
  void armTickReactor(ffi.Pointer<ffi.Void> reactor) =>
      zig.server_native_zig_reactor_wait(reactor);

  @override
  int readTickChunk(
    ffi.Pointer<TickExchangeView> view,
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> outPtr,
    ffi.Pointer<ffi.UintPtr> outLen,
  ) => zig.server_native_zig_reactor_read_chunk(
    view.cast<zig.abi_tick_ExchangeView>(),
    outPtr,
    outLen,
  );

  @override
  void respondTickReactor(
    ffi.Pointer<TickExchangeView> view,
    Uint8List wire,
    bool closeAfter,
  ) {
    final nativeView = view.cast<zig.abi_tick_ExchangeView>();
    final closeFlag = closeAfter ? 1 : 0;
    // Small wire responses write straight into the exchange scratch
    // buffer: no native allocation or ownership transfer.
    final viewRef = view.ref;
    final scratch = viewRef.scratch;
    if (scratch != ffi.nullptr && wire.length <= viewRef.scratchCap) {
      if (wire.isNotEmpty) {
        scratch.asTypedList(wire.length).setAll(0, wire);
      }
      zig.server_native_zig_reactor_respond_inline(
        nativeView,
        wire.length,
        closeFlag,
      );
      return;
    }
    if (wire.isEmpty) {
      zig.server_native_zig_reactor_respond(
        nativeView,
        ffi.nullptr.cast<ffi.Uint8>(),
        0,
        closeFlag,
      );
      return;
    }
    final ptr = zig.server_native_zig_alloc(wire.length);
    if (ptr == ffi.nullptr) {
      // Allocation failure: finish the exchange empty rather than leak
      // or strand the connection in pending.
      zig.server_native_zig_reactor_respond(
        nativeView,
        ffi.nullptr.cast<ffi.Uint8>(),
        0,
        1,
      );
      return;
    }
    ptr.asTypedList(wire.length).setAll(0, wire);
    zig.server_native_zig_reactor_respond(
      nativeView,
      ptr,
      wire.length,
      closeFlag,
    );
  }

  @override
  void respondTickStart(
    ffi.Pointer<TickExchangeView> view,
    Uint8List head,
    bool closeAfter, {
    required bool chunked,
    bool detach = false,
  }) {
    final nativeView = view.cast<zig.abi_tick_ExchangeView>();
    final closeFlag = closeAfter ? 1 : 0;
    final chunkedFlag = chunked ? 1 : 0;
    final detachFlag = detach ? 1 : 0;
    if (head.isEmpty) {
      zig.server_native_zig_reactor_respond_start(
        nativeView,
        ffi.nullptr.cast<ffi.Uint8>(),
        0,
        closeFlag,
        chunkedFlag,
        detachFlag,
      );
      return;
    }
    final ptr = zig.server_native_zig_alloc(head.length);
    if (ptr == ffi.nullptr) {
      zig.server_native_zig_reactor_respond_start(
        nativeView,
        ffi.nullptr.cast<ffi.Uint8>(),
        0,
        1,
        chunkedFlag,
        detachFlag,
      );
      return;
    }
    ptr.asTypedList(head.length).setAll(0, head);
    zig.server_native_zig_reactor_respond_start(
      nativeView,
      ptr,
      head.length,
      closeFlag,
      chunkedFlag,
      detachFlag,
    );
  }

  @override
  void respondTickChunk(ffi.Pointer<TickExchangeView> view, Uint8List chunk) {
    if (chunk.isEmpty) return;
    using((arena) {
      final ptr = arena<ffi.Uint8>(chunk.length);
      ptr.asTypedList(chunk.length).setAll(0, chunk);
      zig.server_native_zig_reactor_respond_chunk(
        view.cast<zig.abi_tick_ExchangeView>(),
        ptr,
        chunk.length,
      );
    });
  }

  @override
  void respondTickEnd(ffi.Pointer<TickExchangeView> view) =>
      zig.server_native_zig_reactor_respond_end(
        view.cast<zig.abi_tick_ExchangeView>(),
      );

  @override
  void abortTick(ffi.Pointer<TickExchangeView> view) => zig
      .server_native_zig_reactor_abort(view.cast<zig.abi_tick_ExchangeView>());

  @override
  void destroyTickReactor(ffi.Pointer<ffi.Void> reactor) {
    if (reactor != ffi.nullptr && reactor == _reactor) _destroyReactor();
  }
}

void _stopProxy(int address) =>
    zig.server_native_zig_stop_proxy_server(ffi.Pointer.fromAddress(address));
