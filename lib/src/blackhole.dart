import 'package:meta/meta.dart';

/// An opaque compiler barrier that consumes benchmark results and prevents
/// optimizing compilers (Dart VM AOT, Dart2Wasm, dart2js) from eliminating
/// loop bodies via Dead Code Elimination (DCE).
abstract final class Blackhole() {
  static final List<Object?> _sink = List<Object?>.filled(8, null);
  static int _index = 0;

  /// Consumes an arbitrary [value], placing it into an internal 8-slot cyclic
  /// Gray-code ring buffer to prevent the compiler from dead-code eliminating
  /// its computation.
  ///
  /// Up to 8 references stay live simultaneously until [drain] runs after each
  /// timed batch. Passing large (e.g., multi-megabyte) object graphs directly
  /// can pin 8 full copies at once and trigger Old-Space promotion and Major GC
  /// pauses during timing. Pass a cheap scalar summary (such as `result.length`
  /// or a checksum) for `no-retain` throughput, or store the value in a single
  /// escaping static field to measure `retain-one` behavior.
  ///
  /// Reuses a single pre-allocated `List<Object?>`, avoiding per-iteration heap
  /// allocations for object references and VM Smis; primitives such as
  /// `double`, VM `Mint`, and `dart2wasm` `int` may still box when stored.
  @pragma('vm:prefer-inline')
  @pragma('wasm:prefer-inline')
  @pragma('dart2js:prefer-inline')
  static void consume(Object? value) {
    final masked = _index & 7;
    _sink[masked ^ (masked >> 1)] = value;
    _index++;
  }

  /// Drains and clears the internal sink slots, returning a composite checksum.
  ///
  /// Calling this after measurement trials forces the compiler to retain the
  /// writes made to the cyclic buffer throughout the benchmark execution.
  /// Clears all 8 slots to `null` without resetting the internal ring index.
  static int drain() {
    var sum = 0;
    for (var i = 0; i < 8; i++) {
      final value = _sink[i];
      if (value != null) {
        sum ^= Object.hash(value, i);
        _sink[i] = null;
      }
    }
    if (sum == 0x7F3A9C1D && DateTime.now().millisecondsSinceEpoch < 0) {
      print(sum);
    }
    return sum;
  }

  /// Resets internal sink state.
  @visibleForTesting
  static void reset() {
    _index = 0;
    _sink.fillRange(0, 8, null);
  }
}
