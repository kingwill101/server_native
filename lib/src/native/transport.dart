import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'tick_abi.dart';
import 'transport_config.dart';
import 'transport_types.dart';

export 'tick_abi.dart'
    show TickBits, TickExchangeView, TickHeaderSlot, TickMethod;

export 'transport_types.dart';

/// Selection is separate from the lifetime of any running server.
abstract interface class NativeTransportBackend {
  int get abiVersion;
  NativeTransport start(NativeTransportConfig config);
}

/// Shared ownership and frame-copying contract. Backend adapters own native
/// lifecycle, notification, flow control, and their matching payload deallocator.
abstract base class NativeTransport {
  NativeTransport(this.handle, this.port);
  final ffi.Pointer<ffi.Void> handle;
  final int port;
  bool closed = false;

  Future<void> closeHttp();
  void close();
  Future<void> closeAsync({bool force = false});
  Future<void> waitForDirectRequestFrame();
  void consumeDirectRequestBytes(int requestId, int count);

  int pushFrame(int requestId, ffi.Pointer<ffi.Uint8> payload, int length);
  int pollFrame(
    int timeoutMs,
    ffi.Pointer<ffi.Uint64> requestId,
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> payload,
    ffi.Pointer<ffi.Uint64> length,
  );
  void freePayload(ffi.Pointer<ffi.Uint8> payload, int length);

  /// Whether this transport can run the synchronous tick reactor. The
  /// Zig backend can; others keep the queued poll loop.
  bool get tickSupported => false;

  /// Creates a tick reactor. The transport owns the waiter wake port
  /// (closed on transport close). The returned pointer is opaque;
  /// exchanges come from [tickReactor] and stay valid until responded
  /// to or the reactor is destroyed.
  ffi.Pointer<ffi.Void> createTickReactor() =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Registers the callback invoked (on the isolate) when the reactor
  /// waiter posts a wakeup. Set before the first tick.
  set tickWakeupHandler(void Function()? handler) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Runs one tick on [reactor], waiting at most [waitUs] microseconds
  /// for work. Returns how many exchange views are ready (at most
  /// [maxViews], read back with [tickViewAt]) and whether more work
  /// remains for Dart (`pending`).
  ({int count, bool pending}) tickReactor(
    ffi.Pointer<ffi.Void> reactor, {
    required int waitUs,
    required int maxViews,
  }) => throw UnsupportedError('tick reactor not supported by this transport');

  /// The [index]-th view of the latest [tickReactor] call on this
  /// transport. Views are native structs owned by the reactor; the
  /// pointer stays valid until the exchange is responded to, across
  /// later ticks.
  ffi.Pointer<TickExchangeView> tickViewAt(int index) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Arms the reactor waiter; call only after a tick reported no
  /// pending work. The waiter posts one message to the create port when
  /// the reactor has events or its next deadline expires.
  void armTickReactor(ffi.Pointer<ffi.Void> reactor) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Pulls the next body slice of a streamed exchange [view]. Returns 1
  /// with a borrowed slice in [outPtr]/[outLen] (copy before the next
  /// call or tick), 0 when no body bytes are buffered yet, -1 at end of
  /// body, and -2 on error.
  int readTickChunk(
    ffi.Pointer<TickExchangeView> view,
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> outPtr,
    ffi.Pointer<ffi.UintPtr> outLen,
  ) => throw UnsupportedError('tick reactor not supported by this transport');

  /// Starts a streamed response for [view] with a full head segment
  /// ([head] includes the final blank line). [chunked] selects HTTP
  /// chunk framing for following chunks; [detach] switches to raw
  /// detached-socket forwarding after the head. Follow with
  /// [respondTickChunk] calls and one [respondTickEnd].
  void respondTickStart(
    ffi.Pointer<TickExchangeView> view,
    Uint8List head,
    bool closeAfter, {
    required bool chunked,
    bool detach = false,
  }) => throw UnsupportedError('tick reactor not supported by this transport');

  /// Queues one framed chunk of a streamed response. [chunk] is
  /// borrowed for the call only.
  void respondTickChunk(ffi.Pointer<TickExchangeView> view, Uint8List chunk) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Ends a streamed response for [view].
  void respondTickEnd(ffi.Pointer<TickExchangeView> view) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Aborts [view]'s exchange after a handler failure: queued
  /// segments flush, then the connection closes (no graceful end).
  void abortTick(ffi.Pointer<TickExchangeView> view) =>
      throw UnsupportedError('tick reactor not supported by this transport');

  /// Records a full-wire response for [view]. Any [wire] bytes are copied
  /// to native memory; ownership of the copy transfers to the reactor.
  void respondTickReactor(
    ffi.Pointer<TickExchangeView> view,
    Uint8List wire,
    bool closeAfter,
  ) => throw UnsupportedError('tick reactor not supported by this transport');

  /// Destroys a reactor from [createTickReactor]. Nullptr is a no-op.
  void destroyTickReactor(ffi.Pointer<ffi.Void> reactor) {}

  bool pushDirectResponseFrame(int requestId, Uint8List payload) {
    if (closed) return false;
    return using((arena) {
      final pointer = arena<ffi.Uint8>(payload.length);
      pointer.asTypedList(payload.length).setAll(0, payload);
      return pushFrame(requestId, pointer, payload.length) != 0;
    });
  }

  Future<bool> pushDirectResponseFrameAsync(
    int requestId,
    Uint8List payload,
  ) async => pushDirectResponseFrame(requestId, payload);

  NativeDirectRequestFrame? pollDirectRequestFrame({int timeoutMs = 50}) {
    if (closed) return null;
    if (timeoutMs < 0) {
      throw ArgumentError.value(
        timeoutMs,
        'timeoutMs',
        'timeoutMs must be >= 0',
      );
    }
    return using((arena) {
      final requestId = arena<ffi.Uint64>();
      final payload = arena<ffi.Pointer<ffi.Uint8>>();
      final length = arena<ffi.Uint64>();
      if (pollFrame(timeoutMs, requestId, payload, length) == 0) return null;
      final pointer = payload.value;
      final size = length.value;
      try {
        return NativeDirectRequestFrame(
          requestId: requestId.value,
          payload: pointer == ffi.nullptr || size == 0
              ? Uint8List(0)
              : Uint8List.fromList(pointer.asTypedList(size)),
        );
      } finally {
        if (pointer != ffi.nullptr) freePayload(pointer, size);
      }
    });
  }
}
