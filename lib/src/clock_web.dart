import 'dart:js_interop';
import 'dart:js_interop_unsafe';

const int _microsecondsPerSecond = 1000000;

/// Creates a high-resolution monotonic [Stopwatch] for web targets.
///
/// Returns the platform [Stopwatch] directly when its frequency is already at
/// least 1 MHz (such as `dart2wasm` and `dart2js` in browsers). On `dart2js`
/// hosts without `window` — including Node.js, D8, and Web Workers —
/// `Stopwatch` falls back to 1 kHz `Date.now()`, so this reads
/// `globalThis.performance.now()` (1 µs resolution) without defining a
/// `globalThis.window` shim, and throws [UnsupportedError] if
/// `globalThis.performance.now` is unavailable.
Stopwatch createStopwatch() {
  final native = Stopwatch();
  if (native.frequency >= _microsecondsPerSecond) return native;
  final performance = _readPerformance();
  if (performance == null) {
    throw UnsupportedError(
      'High-resolution timing requires a >= 1 MHz Stopwatch or '
      'globalThis.performance.now(), but Stopwatch.frequency is '
      '${native.frequency} Hz and globalThis.performance.now is unavailable.',
    );
  }
  return _PerformanceStopwatch(performance);
}

_Performance? _readPerformance() {
  final candidate = globalContext['performance'];
  if (!candidate.isDefinedAndNotNull || !candidate.typeofEquals('object')) {
    return null;
  }
  final object = candidate as JSObject;
  final now = object['now'];
  if (!now.isDefinedAndNotNull || !now.typeofEquals('function')) {
    return null;
  }
  return _Performance(object);
}

extension type _Performance(JSObject _) implements JSObject {
  external double now();
}

final class _PerformanceStopwatch(final _Performance _performance)
    implements Stopwatch {
  double _accumulatedMs = 0.0;
  double _startMs = 0.0;
  bool _isRunning = false;

  @override
  int get frequency => _microsecondsPerSecond;

  @override
  bool get isRunning => _isRunning;

  @override
  void start() {
    if (_isRunning) return;
    _startMs = _performance.now();
    _isRunning = true;
  }

  @override
  void stop() {
    if (!_isRunning) return;
    final delta = _performance.now() - _startMs;
    if (delta > 0.0) _accumulatedMs += delta;
    _isRunning = false;
  }

  @override
  void reset() {
    _accumulatedMs = 0.0;
    if (_isRunning) _startMs = _performance.now();
  }

  double get _elapsedMs {
    if (!_isRunning) return _accumulatedMs;
    final delta = _performance.now() - _startMs;
    return delta > 0.0 ? _accumulatedMs + delta : _accumulatedMs;
  }

  @override
  int get elapsedTicks => (_elapsedMs * 1000.0).round();

  @override
  int get elapsedMicroseconds => elapsedTicks;

  @override
  int get elapsedMilliseconds => elapsedTicks ~/ 1000;

  @override
  Duration get elapsed => Duration(microseconds: elapsedTicks);
}
