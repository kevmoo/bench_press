import 'dart:convert';
import 'dart:io';

import 'package:bench_press/src/cli/compiler.dart';
import 'package:bench_press/src/cli/process_runner.dart';
import 'package:bench_press/src/cli/sdk.dart';
import 'package:bench_press/src/clock.dart';
import 'package:bench_press/src/telemetry/schema.dart';
import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/scaffolding.dart';

const String _probeSource = r'''
import 'dart:convert';

import 'package:bench_press/src/clock.dart';

void main() {
  final raw = Stopwatch();
  final Stopwatch sw;
  try {
    sw = createStopwatch();
  } on UnsupportedError catch (e) {
    print(jsonEncode({
      'rawFreq': raw.frequency,
      'error': 'unsupported',
      'message': e.message,
    }));
    return;
  }

  final initialRunning = sw.isRunning;
  final initialTicks = sw.elapsedTicks;

  // Idempotent stop while stopped.
  sw.stop();
  final afterStoppedStop = sw.elapsedTicks;

  sw.start();
  final runningAfterStart = sw.isRunning;
  final t0 = sw.elapsedTicks;
  // Idempotent start while running.
  sw.start();
  var sink = 0;
  for (var i = 0; i < 500000; i++) {
    sink = (sink * 31 + i) & 0x7fffffff;
  }
  final t1 = sw.elapsedTicks;
  sw.stop();
  final runningAfterStop = sw.isRunning;
  final stoppedTicks = sw.elapsedTicks;
  final stoppedUs = sw.elapsedMicroseconds;
  final stoppedMs = sw.elapsedMilliseconds;
  final stoppedDurationUs = sw.elapsed.inMicroseconds;
  // Idempotent stop while already stopped.
  sw.stop();
  final stoppedTicksAgain = sw.elapsedTicks;

  // Reset while stopped clears elapsed and stays stopped.
  sw.reset();
  final afterStoppedResetTicks = sw.elapsedTicks;
  final afterStoppedResetRunning = sw.isRunning;

  // Reset while running clears elapsed and keeps running.
  sw.start();
  final r0 = sw.elapsedTicks;
  sw.reset();
  final afterRunningResetRunning = sw.isRunning;
  final r1 = sw.elapsedTicks;
  sw.stop();
  final r2 = sw.elapsedTicks;

  String uriBase;
  try {
    sink ^= Uri.base.toString().length;
    uriBase = 'ok';
  } on UnsupportedError {
    uriBase = 'unsupported';
  } on Object catch (e) {
    uriBase = 'error:$e';
  }

  print(jsonEncode({
    'rawFreq': raw.frequency,
    'freq': sw.frequency,
    'initialRunning': initialRunning,
    'initialTicks': initialTicks,
    'afterStoppedStop': afterStoppedStop,
    'runningAfterStart': runningAfterStart,
    't0': t0,
    't1': t1,
    'runningAfterStop': runningAfterStop,
    'stoppedTicks': stoppedTicks,
    'stoppedUs': stoppedUs,
    'stoppedMs': stoppedMs,
    'stoppedDurationUs': stoppedDurationUs,
    'stoppedTicksAgain': stoppedTicksAgain,
    'afterStoppedResetTicks': afterStoppedResetTicks,
    'afterStoppedResetRunning': afterStoppedResetRunning,
    'r0': r0,
    'afterRunningResetRunning': afterRunningResetRunning,
    'r1': r1,
    'r2': r2,
    'uriBase': uriBase,
    'sink': sink,
  }));
}
''';

const String _e2eBenchmarkSource = r'''
import 'package:bench_press/bench_press.dart';

int _spin(int count) {
  var acc = 1;
  for (var i = 0; i < count; i++) {
    acc = (acc * 31 + i) & 0x7fffffff;
  }
  return acc;
}

const BenchmarkConfig _fastConfig = BenchmarkConfig(
  minWarmupIterations: 2,
  maxWarmupIterations: 4,
  targetBatchDuration: Duration(milliseconds: 5),
);

final class _SyncWork extends Benchmark {
  _SyncWork() : super('sync_work', config: _fastConfig);

  @override
  void run() {
    Blackhole.consume(_spin(20000));
  }
}

final class _AsyncWork extends AsyncBenchmark {
  _AsyncWork() : super('async_work', config: _fastConfig);

  @override
  Future<void> run() async {
    await Future<void>.delayed(Duration.zero);
    Blackhole.consume(_spin(10000));
  }
}

void main(List<String> args) =>
    mainBenchmarkSuite([_SyncWork(), _AsyncWork()], args);
''';

Future<CompilationResult> _compileJs(
  Directory dir,
  String fileName,
  String source,
) async {
  final sourceFile = File(p.join(dir.path, fileName))
    ..writeAsStringSync(source);
  final outDir = Directory(p.join(dir.path, '${fileName}_out'));
  final result = await const TargetCompiler().compile(
    sourceFile: sourceFile,
    runtime: TargetRuntime.js,
    outputDir: outDir,
  );
  check(result.success, because: '${result.stdout}\n${result.stderr}').isTrue;
  return result;
}

Map<String, Object?> _decodeJsonLine(String stdout) =>
    jsonDecode(stdout.trim().split('\n').last) as Map<String, Object?>;

Future<Map<String, Object?>> _runNodeProbe(
  String nodeExe,
  String jsArtifactPath, {
  String setupJs = '',
}) async {
  final script =
      'globalThis.self = globalThis;\n'
      '$setupJs\n'
      'require(process.argv[1]);\n';
  final proc = await Process.run(nodeExe, ['-e', script, jsArtifactPath]);
  check(proc.exitCode, because: proc.stderr.toString()).equals(0);
  return _decodeJsonLine(proc.stdout.toString());
}

void _assertStopwatchContract(Map<String, Object?> data) {
  check(data['initialRunning']).equals(false);
  check(data['initialTicks']).equals(0);
  check(data['afterStoppedStop']).equals(0);
  check(data['runningAfterStart']).equals(true);
  final t0 = data['t0']! as int;
  final t1 = data['t1']! as int;
  final stoppedTicks = data['stoppedTicks']! as int;
  check(t0).isGreaterOrEqual(0);
  check(t1).isGreaterOrEqual(t0);
  check(stoppedTicks).isGreaterOrEqual(t1);
  check(data['runningAfterStop']).equals(false);
  check(data['stoppedUs']).equals(stoppedTicks);
  check(data['stoppedMs']).equals(stoppedTicks ~/ 1000);
  check(data['stoppedDurationUs']).equals(stoppedTicks);
  check(data['stoppedTicksAgain']).equals(stoppedTicks);
  check(data['afterStoppedResetTicks']).equals(0);
  check(data['afterStoppedResetRunning']).equals(false);
  check(data['afterRunningResetRunning']).equals(true);
  final r1 = data['r1']! as int;
  final r2 = data['r2']! as int;
  check(data['r0']! as int).isGreaterOrEqual(0);
  check(r1).isGreaterOrEqual(0);
  check(r2).isGreaterOrEqual(r1);
}

void main() {
  const sdk = DartSdk();
  final nodeExe = sdk.nodeExecutable;
  final d8Exe = sdk.d8Executable;

  test('VM createStopwatch reports >= 1 MHz and honors Stopwatch contract', () {
    final sw = createStopwatch();
    check(sw.frequency).isGreaterOrEqual(1000000);
    check(sw.isRunning).isFalse;
    check(sw.elapsedTicks).equals(0);

    sw.stop();
    check(sw.elapsedTicks).equals(0);

    sw.start();
    check(sw.isRunning).isTrue;
    final t0 = sw.elapsedTicks;
    sw.start();
    while (sw.elapsedTicks == t0) {}
    final t1 = sw.elapsedTicks;
    sw.stop();
    check(sw.isRunning).isFalse;
    check(t1).isGreaterThan(t0);
    final stopped = sw.elapsedTicks;
    sw.stop();
    check(sw.elapsedTicks).equals(stopped);

    sw.reset();
    check(sw.isRunning).isFalse;
    check(sw.elapsedTicks).equals(0);

    sw.start();
    while (sw.elapsedTicks == 0) {}
    sw.reset();
    check(sw.isRunning).isTrue;
    check(sw.elapsedTicks).isGreaterOrEqual(0);
    sw.stop();
  });

  group('JS clock probe', () {
    late String probeJsPath;

    setUpAll(() async {
      if (nodeExe == null && d8Exe == null) return;
      final tempDir = Directory.systemTemp.createTempSync(
        'bench_press_clock_probe_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final compiled = await _compileJs(tempDir, 'probe.dart', _probeSource);
      probeJsPath = compiled.artifactPath!;
    });

    test(
      'Node.js uses performance.now() at 1 MHz without defining window',
      () async {
        const script =
            'globalThis.self = globalThis; '
            'require(process.argv[1]); '
            'console.log(JSON.stringify({typeofWindow: typeof window}));';
        final proc = await Process.run(nodeExe!, ['-e', script, probeJsPath]);
        check(proc.exitCode, because: proc.stderr.toString()).equals(0);
        final lines = proc.stdout.toString().trim().split('\n');
        final data =
            jsonDecode(lines[lines.length - 2]) as Map<String, Object?>;
        final meta = jsonDecode(lines.last) as Map<String, Object?>;

        check(data['rawFreq']).equals(1000);
        check(data['freq']).equals(1000000);
        check(data['uriBase']).equals('unsupported');
        check(meta['typeofWindow']).equals('undefined');
        _assertStopwatchContract(data);
      },
      skip: nodeExe == null ? 'Node.js not found' : null,
      timeout: const Timeout.factor(2),
    );

    test(
      'Node.js clamps backward/NaN deltas and rounds fractional microseconds',
      () async {
        // Sequence matching _probeSource calls:
        // start(32.323), t0(32.323), t1(NaN), stop(36.119 -> 3795.9999999999995
        // -> rounds to 3796), start(50.0), r0(49.0 backward -> 0), reset(60.0),
        // r1(60.25 -> 250), stop(61.5 -> 1500).
        const setupJs = '''
const seq = [32.323, 32.323, NaN, 36.119, 50.0, 49.0, 60.0, 60.25, 61.5];
let idx = 0;
globalThis.performance = {
  now: () => seq[Math.min(idx++, seq.length - 1)],
};
''';
        final data = await _runNodeProbe(
          nodeExe!,
          probeJsPath,
          setupJs: setupJs,
        );
        check(data['freq']).equals(1000000);
        check(data['t0']).equals(0);
        check(data['t1']).equals(0);
        check(data['stoppedTicks']).equals(3796);
        check(data['stoppedUs']).equals(3796);
        check(data['stoppedMs']).equals(3);
        check(data['stoppedDurationUs']).equals(3796);
        check(data['r0']).equals(0);
        check(data['r1']).equals(250);
        check(data['r2']).equals(1500);
      },
      skip: nodeExe == null ? 'Node.js not found' : null,
    );

    test(
      'Node.js throws UnsupportedError when performance is missing or invalid',
      () async {
        for (final setupJs in const [
          'delete globalThis.performance;',
          'globalThis.performance = null;',
          'globalThis.performance = {};',
          'globalThis.performance = 123;',
        ]) {
          final data = await _runNodeProbe(
            nodeExe!,
            probeJsPath,
            setupJs: setupJs,
          );
          check(data['rawFreq'], because: setupJs).equals(1000);
          check(data['error'], because: setupJs).equals('unsupported');
          check(
            data['message'],
            because: setupJs,
          ).isA<String>().contains('performance.now');
        }
      },
      skip: nodeExe == null ? 'Node.js not found' : null,
    );

    test(
      'D8 uses performance.now() at 1 MHz',
      () async {
        final proc = await Process.run(d8Exe!, [probeJsPath]);
        check(proc.exitCode, because: proc.stderr.toString()).equals(0);
        final data = _decodeJsonLine(proc.stdout.toString());
        check(data['freq']).equals(1000000);
        _assertStopwatchContract(data);
      },
      skip: d8Exe == null ? 'D8 not found' : null,
      timeout: const Timeout.factor(2),
    );
  });

  test(
    'Node.js end-to-end JS benchmark records sub-ms batch durations and '
    'forwards CLI args for sync and async benchmarks',
    () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'bench_press_clock_e2e_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final compiled = await _compileJs(
        tempDir,
        'e2e_bench.dart',
        _e2eBenchmarkSource,
      );
      const runner = BenchmarkProcessRunner(sdk: sdk);
      final exec = await runner.execute(
        compilationResult: compiled,
        trials: 8,
        forceRun: true,
      );

      check(exec.success, because: exec.errorMessage ?? exec.stderr).isTrue;
      final suite = exec.suiteResult;
      check(suite).isNotNull();

      final syncEntry = suite!.findEntry('sync_work', 'js');
      final asyncEntry = suite.findEntry('async_work', 'js');
      check(syncEntry).isNotNull();
      check(asyncEntry).isNotNull();

      check(syncEntry!.samples).equals(8);
      check(asyncEntry!.samples).equals(8);
      check(asyncEntry.mode).equals('async');

      final iterations = syncEntry.calibratedBatchIterations;
      check(iterations).isNotNull();
      final batchUs = [
        for (final ns in syncEntry.rawTrialsNs)
          (ns * iterations! / 1000.0).round(),
      ];
      check(batchUs, because: 'batchUs=$batchUs').any(.it()..isGreaterThan(0));
      check(
        batchUs.any((us) => us % 1000 != 0),
        because: 'Expected sync sub-ms resolution, got batchUs=$batchUs',
      ).isTrue;

      final asyncIterations = asyncEntry.calibratedBatchIterations;
      check(asyncIterations).isNotNull();
      final asyncBatchUs = [
        for (final ns in asyncEntry.rawTrialsNs)
          (ns * asyncIterations! / 1000.0).round(),
      ];
      check(
        asyncBatchUs.any((us) => us % 1000 != 0),
        because: 'Expected async sub-ms resolution, got $asyncBatchUs',
      ).isTrue;
    },
    skip: nodeExe == null ? 'Node.js not found' : null,
    timeout: const Timeout.factor(2),
  );
}
