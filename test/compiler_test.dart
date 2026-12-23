import 'dart:io';

import 'package:bench_press/src/cli/compiler.dart';
import 'package:bench_press/src/cli/process_runner.dart';
import 'package:bench_press/src/cli/sdk.dart';
import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/scaffolding.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;

import 'test_helpers.dart';

void main() {
  group('TargetCompiler', () {
    test(
      'JIT compilation returns instant success pointing to source',
      () async {
        await d.file('dummy.dart', 'void main() {}').create();
        final dummySource = File(d.path('dummy.dart'));

        const compiler = TargetCompiler();
        final result = await compiler.compile(
          sourceFile: dummySource,
          runtime: TargetRuntime.jit,
        );

        check(result.success).isTrue;
        check(result.runtime).equals(TargetRuntime.jit);
        check(result.artifactPath)
            .equals(p.normalize(dummySource.absolute.path));
        check(result.runnerScriptPath).isNull;
        check(result.exitCode).equals(0);
      },
    );

    test('AOT compilation builds standalone binary', () async {
      final sourceFile = writeSyncBenchmark(
        fileName: 'simple_bench.dart',
        className: 'FastBenchmark',
        name: 'fast',
      );

      const compiler = TargetCompiler();
      final outDir = Directory(d.path('bin'));

      final result = await compiler.compile(
        sourceFile: sourceFile,
        runtime: TargetRuntime.aot,
        outputDir: outDir,
      );

      check(result.success).isTrue;
      check(result.artifactPath).isNotNull();
      check(File(result.artifactPath!).existsSync()).isTrue;
      check(result.exitCode).equals(0);
    });

    test('JS compilation builds javascript artifact', () async {
      final sourceFile = writeSyncBenchmark(
        fileName: 'simple_js.dart',
        className: 'JsBenchmark',
        name: 'js_bench',
        body: 'Blackhole.consume(2);',
      );

      const compiler = TargetCompiler();
      final outDir = Directory(d.path('js_out'));

      final result = await compiler.compile(
        sourceFile: sourceFile,
        runtime: TargetRuntime.js,
        outputDir: outDir,
      );

      check(result.success).isTrue;
      check(result.artifactPath).isNotNull();
      check(File(result.artifactPath!).existsSync()).isTrue;
      check(result.runnerScriptPath).isNotNull();
      check(result.runnerScriptPath).not(.it()..equals(result.artifactPath));
      check(result.runnerScriptPath!).endsWith('.node.cjs');
      check(File(result.runnerScriptPath!).existsSync()).isTrue;
      check(File(result.runnerScriptPath!).readAsStringSync())
          .contains('globalThis.self');
    });

    test(
      'WASM compilation builds wasm artifact and .run.mjs wrapper',
      () async {
        final sourceFile = writeSyncBenchmark(
          fileName: 'simple_wasm.dart',
          className: 'WasmBenchmark',
          name: 'wasm_bench',
          body: 'Blackhole.consume(3);',
        );

        const compiler = TargetCompiler();
        final outDir = Directory(d.path('wasm_out'));

        final result = await compiler.compile(
          sourceFile: sourceFile,
          runtime: TargetRuntime.wasm,
          outputDir: outDir,
        );

        check(result.success).isTrue;
        check(result.artifactPath).isNotNull();
        check(File(result.artifactPath!).existsSync()).isTrue;
        check(result.runnerScriptPath).isNotNull();
        check(result.runnerScriptPath).not(.it()..equals(result.artifactPath));
        check(result.runnerScriptPath!).endsWith('.run.mjs');
        check(File(result.runnerScriptPath!).existsSync()).isTrue;
        check(File(result.runnerScriptPath!).readAsStringSync())
            .contains('instantiatedApp.invokeMain');
      },
    );

    test('compiled JS benchmark executes cleanly under Node.js with '
        'package.json type: module', () async {
      const sdk = DartSdk();
      if (sdk.nodeExecutable == null) return;

      await d.file('package.json', '{"type": "module"}').create();
      final sourceFile = writeSyncBenchmark(
        fileName: 'exec_js.dart',
        className: 'SimpleJsBenchmark',
        name: 'simple_js',
        body: 'Blackhole.consume(42);',
      );

      const compiler = TargetCompiler();
      final outDir = Directory(d.path('js_out'));

      final compileResult = await compiler.compile(
        sourceFile: sourceFile,
        runtime: TargetRuntime.js,
        outputDir: outDir,
      );

      check(compileResult.success).isTrue;
      check(compileResult.runnerScriptPath).isNotNull();

      const runner = BenchmarkProcessRunner(sdk: sdk);
      final runResult = await runner.execute(
        compilationResult: compileResult,
        validate: true,
      );

      check(runResult.success).isTrue;
      check(runResult.exitCode).equals(0);
      check(runResult.suiteResult).isNotNull();
      check(runResult.suiteResult!.benchmarks).isNotEmpty;
    });

    test('compiled WASM benchmark executes cleanly under Node.js', () async {
      const sdk = DartSdk();
      if (sdk.nodeExecutable == null) return;

      final sourceFile = writeSyncBenchmark(
        fileName: 'exec_wasm.dart',
        className: 'SimpleWasmBenchmark',
        name: 'simple_wasm',
        body: 'Blackhole.consume(100);',
      );

      const compiler = TargetCompiler();
      final outDir = Directory(d.path('wasm_out'));

      final compileResult = await compiler.compile(
        sourceFile: sourceFile,
        runtime: TargetRuntime.wasm,
        outputDir: outDir,
      );

      check(compileResult.success).isTrue;
      check(compileResult.runnerScriptPath).isNotNull();

      const runner = BenchmarkProcessRunner(sdk: sdk);
      final runResult = await runner.execute(
        compilationResult: compileResult,
        validate: true,
      );

      check(runResult.success).isTrue;
      check(runResult.exitCode).equals(0);
      check(runResult.suiteResult).isNotNull();
      check(runResult.suiteResult!.benchmarks).isNotEmpty;
    });

    test('returns failure when SDK is not found', () async {
      await d.file('dummy.dart', 'void main() {}').create();

      const compiler = TargetCompiler(
        sdk: DartSdk(
          customSdkPath: '/non_existent_path',
          environment: {'PATH': ''},
        ),
      );

      final result = await compiler.compile(
        sourceFile: File(d.path('dummy.dart')),
        runtime: TargetRuntime.aot,
      );

      check(result.success).isFalse;
      // The configured path is the actual cause, so it must be named. The
      // previous message blamed PATH and DART_SDK, neither of which was
      // consulted once customSdkPath was supplied.
      check(result.stderr).contains('/non_existent_path');
    });

    test('CompilationResult toString produces descriptive output', () {
      const result = CompilationResult(
        success: true,
        runtime: TargetRuntime.aot,
        sourcePath: '/path/to/bench.dart',
        artifactPath: '/path/to/bench.exe',
        compilationDuration: Duration(milliseconds: 150),
        stdout: '',
        stderr: '',
        exitCode: 0,
      );

      check(result.toString()).contains('CompilationResult(aot');
      check(result.toString()).contains('success: true');
      check(result.toString()).contains('150ms');
    });

    test('returns failure when compiling invalid Dart source', () async {
      await d
          .file('invalid.dart', 'void main() { this is not valid dart syntax }')
          .create();

      const compiler = TargetCompiler();
      final result = await compiler.compile(
        sourceFile: File(d.path('invalid.dart')),
        runtime: TargetRuntime.aot,
      );

      check(result.success).isFalse;
      check(result.exitCode).not(.it()..equals(0));
      check(result.artifactPath).isNull;
      check(result.stderr).isNotEmpty;
    });

    test('compile handles execution exception gracefully', () async {
      await d.file('dummy.dart', 'void main() {}').create();

      const compiler = TargetCompiler();
      final result = await compiler.compile(
        sourceFile: File(d.path('dummy.dart')),
        runtime: TargetRuntime.aot,
        workingDirectory: '/non_existent_working_dir_12345',
      );

      check(result.success).isFalse;
      check(result.stderr).contains('Compiler execution failed');
    });

    test('compile passes extra compilerFlags', () async {
      final source = writeSyncBenchmark(
        fileName: 'flagged_bench.dart',
        className: 'FlagBench',
        name: 'flag_bench',
      );

      const compiler = TargetCompiler();
      final result = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.aot,
        compilerFlags: ['--define=CUSTOM_DEFINE=true'],
      );

      check(result.success).isTrue;
    });

    test('compilation caching caches artifact, hits cache on repeat, '
        'invalidates on source edit, and respects useCache: false', () async {
      final source = writeSyncBenchmark(
        fileName: 'cache_bench.dart',
        className: 'CacheBench',
        name: 'cache_bench',
      );

      const compiler = TargetCompiler();
      final outDir = Directory(d.path('out'));

      final result1 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.aot,
        outputDir: outDir,
      );
      check(result1.success).isTrue;
      check(result1.cacheHit).isFalse;
      check(result1.artifactPath).isNotNull();
      check(File(result1.artifactPath!).existsSync()).isTrue;

      final result2 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.aot,
        outputDir: outDir,
      );
      check(result2.success).isTrue;
      check(result2.cacheHit).isTrue;
      check(result2.compilationDuration).equals(Duration.zero);
      check(result2.artifactPath).isNotNull();
      check(File(result2.artifactPath!).existsSync()).isTrue;

      const runner = BenchmarkProcessRunner();
      final execResult = await runner.execute(
        compilationResult: result2,
        validate: true,
      );
      check(execResult.success).isTrue;

      final result3 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.aot,
        outputDir: outDir,
        useCache: false,
      );
      check(result3.success).isTrue;
      check(result3.cacheHit).isFalse;

      writeSyncBenchmark(
        fileName: 'cache_bench.dart',
        className: 'CacheBench',
        name: 'cache_bench_modified',
        body: 'Blackhole.consume(2);',
      );
      final result4 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.aot,
        outputDir: outDir,
      );
      check(result4.success).isTrue;
      check(result4.cacheHit).isFalse;
    });

    test('effectiveFlags applies Flutter Web release defaults and deduplicates '
        'explicit optimization overrides', () {
      check(TargetCompiler.effectiveFlags(TargetRuntime.jit))
          .deepEquals(const <String>[]);
      check(TargetCompiler.effectiveFlags(TargetRuntime.jit, const ['-O2']))
          .deepEquals(const <String>[]);
      check(TargetCompiler.effectiveFlags(TargetRuntime.aot))
          .deepEquals(const <String>[]);
      check(
        TargetCompiler.effectiveFlags(TargetRuntime.aot, const [
          '--define=FOO=1',
        ]),
      ).deepEquals(const ['--define=FOO=1']);

      // JS defaults to -O4, skips default when any -O* flag is present.
      check(TargetCompiler.effectiveFlags(TargetRuntime.js))
          .deepEquals(const ['-O4']);
      check(TargetCompiler.effectiveFlags(TargetRuntime.js, const ['-O2']))
          .deepEquals(const ['-O2']);
      check(TargetCompiler.effectiveFlags(TargetRuntime.js, const ['-O0']))
          .deepEquals(const ['-O0']);
      check(
        TargetCompiler.effectiveFlags(TargetRuntime.js, const ['-O2', '-O3']),
      ).deepEquals(const ['-O2', '-O3']);
      for (final nonOpt in const [
        '--no-minify',
        '--omit-implicit-checks',
        '--trust-primitives',
        '--lax-runtime-type-to-string',
        '--omit-late-names',
      ]) {
        check(TargetCompiler.effectiveFlags(TargetRuntime.js, [nonOpt]))
            .deepEquals(['-O4', nonOpt]);
      }

      // Wasm defaults to -O2, skips default on -O*, --optimization-level,
      // and -E / --extra-compiler-option opt overrides.
      check(TargetCompiler.effectiveFlags(TargetRuntime.wasm))
          .deepEquals(const ['-O2']);
      for (final wasmOverride in const <List<String>>[
        ['-O4'],
        ['-O', '4'],
        ['--optimization-level=4'],
        ['--optimization-level', '4'],
        ['-E', '-O4'],
        ['-E', '--optimization-level=4'],
        ['--extra-compiler-option', '-O4'],
        ['--extra-compiler-option=-O4'],
        ['--extra-compiler-option=--optimization-level=4'],
        ['-E-O4'],
        ['-E=-O4'],
        ['-O2', '-O4'],
      ]) {
        check(TargetCompiler.effectiveFlags(TargetRuntime.wasm, wasmOverride))
            .deepEquals(wasmOverride);
      }
      for (final nonOpt in const <List<String>>[
        ['--no-minify'],
        ['-E', '--no-minify'],
        ['--omit-implicit-checks'],
        ['--trust-primitives'],
        ['--lax-runtime-type-to-string'],
        ['--omit-late-names'],
        ['--define=FOO=-O4'],
        ['-E'],
      ]) {
        check(TargetCompiler.effectiveFlags(TargetRuntime.wasm, nonOpt))
            .deepEquals(['-O2', ...nonOpt]);
      }
    });

    test('JS and Wasm compilation hash effective -O flags and invalidate cache '
        'cleanly when overridden', () async {
      final source = writeSyncBenchmark(
        fileName: 'opt_cache_bench.dart',
        className: 'OptCacheBench',
        name: 'opt_cache_bench',
        body: 'Blackhole.consume(7);',
      );
      const compiler = TargetCompiler();

      final jsDir = Directory(d.path('js_opt_out'));
      final jsDefault = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        outputDir: jsDir,
      );
      check(jsDefault.success).isTrue;
      check(jsDefault.cacheHit).isFalse;
      check(jsDefault.compilerFlags).deepEquals(const ['-O4']);
      final jsCacheKey = File('${jsDefault.artifactPath!}.cache_key');
      check(jsCacheKey.readAsStringSync()).contains('flag:-O4');

      final jsDefaultHit = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        outputDir: jsDir,
      );
      check(jsDefaultHit.success).isTrue;
      check(jsDefaultHit.cacheHit).isTrue;
      check(jsDefaultHit.compilerFlags).deepEquals(const ['-O4']);

      final jsO2 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        outputDir: jsDir,
        compilerFlags: const ['-O2'],
      );
      check(jsO2.success).isTrue;
      check(jsO2.cacheHit).isFalse;
      check(jsO2.compilerFlags).deepEquals(const ['-O2']);
      check(jsO2.stdout).not(.it()..contains('ignored due to preceding'));
      check(jsCacheKey.readAsStringSync())
        ..contains('flag:-O2')
        ..not(.it()..contains('flag:-O4'));

      final wasmDir = Directory(d.path('wasm_opt_out'));
      final wasmDefault = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.wasm,
        outputDir: wasmDir,
      );
      check(wasmDefault.success).isTrue;
      check(wasmDefault.cacheHit).isFalse;
      check(wasmDefault.compilerFlags).deepEquals(const ['-O2']);
      final wasmCacheKey = File('${wasmDefault.artifactPath!}.cache_key');
      check(wasmCacheKey.readAsStringSync()).contains('flag:-O2');

      final wasmO4 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.wasm,
        outputDir: wasmDir,
        compilerFlags: const ['-O4'],
      );
      check(wasmO4.success).isTrue;
      check(wasmO4.cacheHit).isFalse;
      check(wasmO4.compilerFlags).deepEquals(const ['-O4']);
      check(wasmCacheKey.readAsStringSync())
        ..contains('flag:-O4')
        ..not(.it()..contains('flag:-O2'));
    });

    test('default build outputDir isolates artifacts across distinct compiler '
        'flags without clobbering', () async {
      final source = writeSyncBenchmark(
        fileName: 'isolated_flags_bench.dart',
        className: 'IsolatedFlagsBench',
        name: 'isolated_flags_bench',
        body: 'Blackhole.consume(11);',
      );
      const compiler = TargetCompiler();

      final o2 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        compilerFlags: const ['-O2'],
      );
      final o4 = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        compilerFlags: const ['-O4'],
      );
      addTearDown(() {
        for (final path in [o2.artifactPath, o4.artifactPath]) {
          if (path != null) {
            final dir = File(path).parent;
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          }
        }
      });

      check(o2.success).isTrue;
      check(o4.success).isTrue;
      check(o2.artifactPath).isNotNull();
      check(o4.artifactPath).isNotNull();
      check(o2.artifactPath).not(.it()..equals(o4.artifactPath));
      check(File(o2.artifactPath!).existsSync()).isTrue;
      check(File(o4.artifactPath!).existsSync()).isTrue;
      check(File('${o2.artifactPath!}.cache_key').readAsStringSync())
          .contains('flag:-O2');
      check(File('${o4.artifactPath!}.cache_key').readAsStringSync())
          .contains('flag:-O4');

      // Re-compiling the first flag set hits its isolated cache entry.
      final o2Repeat = await compiler.compile(
        sourceFile: source,
        runtime: TargetRuntime.js,
        compilerFlags: const ['-O2'],
      );
      check(o2Repeat.success).isTrue;
      check(o2Repeat.cacheHit).isTrue;
      check(o2Repeat.artifactPath).equals(o2.artifactPath);
    });
  });
}
