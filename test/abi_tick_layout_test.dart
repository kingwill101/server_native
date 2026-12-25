import 'dart:ffi';

import 'package:server_native/src/native/tick_abi.dart';
import 'package:test/test.dart';

/// tick_abi.dart mirrors zig/src/abi_tick.zig. The Zig side asserts the
/// same sizes and bit offsets at comptime; a field added on one side
/// alone fails here or there.
void main() {
  test('tick ABI layout matches the Zig side', () {
    // Sizes are the contract both sides assert; field offsets are pinned
    // by comptime asserts in abi_tick.zig (dart:ffi has no offsetOf here,
    // and equal total size + identical field sequence/alignment implies
    // equal offsets).
    expect(sizeOf<TickHeaderSlot>(), 16);
    expect(sizeOf<TickExchangeView>(), 120);
  });
}
