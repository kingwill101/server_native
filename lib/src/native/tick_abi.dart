import 'dart:ffi' as ffi;

/// Mirror of zig/src/abi_tick.zig. The Zig side asserts sizes and bit
/// offsets at comptime; test/abi_tick_layout_test.dart asserts the Dart
/// sizes. A field added on one side alone fails one of those checks.
final class TickHeaderSlot extends ffi.Struct {
  @ffi.Uint32()
  external int nameOff;

  @ffi.Int32()
  external int nameId;

  @ffi.Uint32()
  external int valueOff;

  @ffi.Uint32()
  external int valueLen;
}

/// Mirror of abi_tick.ExchangeView (120 bytes). `bits` packs
/// method/version/ports/flags; see [_TickBits] readers in the tick drain.
final class TickExchangeView extends ffi.Struct {
  @ffi.Uint64()
  external int bits;

  @ffi.Uint64()
  external int remoteAddrLow;

  @ffi.Uint64()
  external int remoteAddrHigh;

  external ffi.Pointer<ffi.Uint8> head;

  @ffi.Uint32()
  external int headLen;

  @ffi.Uint32()
  external int targetOff;

  @ffi.Uint32()
  external int targetLen;

  @ffi.Uint32()
  external int headerCount;

  external ffi.Pointer<TickHeaderSlot> headers;

  external ffi.Pointer<ffi.Uint8> body;

  @ffi.Uint64()
  external int bodyLen;

  @ffi.Uint8()
  external int peerGone;

  @ffi.Uint8()
  external int writeFailed;

  @ffi.Uint32()
  external int chunksWritten;

  external ffi.Pointer<ffi.Uint8> scratch;

  @ffi.Uint32()
  external int scratchCap;

  @ffi.Uint32()
  external int wsPongs;

  @ffi.Uint32()
  external int dateOff;

  @ffi.Uint64()
  external int requestId;

  @ffi.Bool()
  external bool tls;
}

/// Bit offsets of TickExchangeView.bits (pinned in abi_tick.zig).
abstract final class TickBits {
  static const method = 0;
  static const version = 8;
  static const remotePort = 16;
  static const localPort = 32;
  static const keepAlive = 48;
  static const bodyStreamed = 49;
  static const remoteV6 = 52;
  static const slot = 53;
}

/// Method ids in TickExchangeView.bits (conn.zig methodId table).
abstract final class TickMethod {
  static const other = 0;
  static const get = 1;
  static const head = 2;
  static const post = 3;
  static const put = 4;
  static const delete = 5;
  static const patch = 6;
  static const options = 7;
  static const trace = 8;
  static const connect = 9;
}
