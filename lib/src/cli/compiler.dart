import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'sdk.dart';

/// The result of compiling a benchmark source file for a specific target.
final class const CompilationResult({
  /// Whether the compilation exited successfully with code 0.
  required final bool success,

  /// The target runtime compiled for.
  required final TargetRuntime runtime,

  /// The original Dart source file path.
  required final String sourcePath,

  /// The primary output binary or bytecode artifact path (e.g. `.exe`, `.wasm`,
  /// `.js`), or the source file path for JIT.
  final String? artifactPath,

  /// The runner script path (e.g. `.mjs` for Wasm, `.js` for JavaScript), or
  /// `null` if the artifact is directly executable.
  final String? runnerScriptPath,

  /// Total time spent compiling.
  required final Duration compilationDuration,

  /// Subprocess standard output stream from the compiler.
  required final String stdout,

  /// Subprocess standard error stream from the compiler.
  required final String stderr,

  /// Subprocess exit code.
  required final int exitCode,

  /// Whether this result was served from the compilation cache.
  final bool cacheHit = false,

  /// The effective compiler flags passed to `dart compile` (including default
  /// optimization flags).
  final List<String> compilerFlags = const [],
}) {
  @override
  String toString() =>
      'CompilationResult($runtime, success: $success, '
      'artifact: $artifactPath, '
      'cacheHit: $cacheHit, '
      'duration: ${compilationDuration.inMilliseconds}ms)';
}

/// Orchestrates compilation of Dart benchmark source files into native, Wasm,
/// and JavaScript artifacts.
final class const TargetCompiler({final DartSdk sdk = const DartSdk()}) {
  /// Returns the effective compiler flags passed to `dart compile` for
  /// [runtime], prepending the `flutter build web` release default (`-O4` for
  /// JS, `-O2` for Wasm) unless [extraFlags] already specifies an optimization
  /// level.
  ///
  /// Returns an empty list for [TargetRuntime.jit] (which is not compiled) and
  /// passes [extraFlags] unchanged for [TargetRuntime.aot].
  static List<String> effectiveFlags(
    TargetRuntime runtime, [
    List<String> extraFlags = const [],
  ]) {
    switch (runtime) {
      case TargetRuntime.jit:
        return const [];
      case TargetRuntime.aot:
        return List<String>.unmodifiable(extraFlags);
      case TargetRuntime.wasm:
        if (_hasWasmOptimizationFlag(extraFlags)) {
          return List<String>.unmodifiable(extraFlags);
        }
        return List<String>.unmodifiable(['-O2', ...extraFlags]);
      case TargetRuntime.js:
        if (_hasJsOptimizationFlag(extraFlags)) {
          return List<String>.unmodifiable(extraFlags);
        }
        return List<String>.unmodifiable(['-O4', ...extraFlags]);
    }
  }

  static bool _hasJsOptimizationFlag(List<String> flags) =>
      flags.any((flag) => flag.startsWith('-O'));

  static bool _hasWasmOptimizationFlag(List<String> flags) {
    for (var i = 0; i < flags.length; i++) {
      if (_isWasmOptToken(flags[i])) return true;
      final extra = _extractWasmExtraOption(flags, i);
      if (extra != null && _isWasmOptToken(extra)) return true;
    }
    return false;
  }

  static bool _isWasmOptToken(String flag) =>
      flag.startsWith('-O') ||
      flag == '--optimization-level' ||
      flag.startsWith('--optimization-level=');

  static String? _extractWasmExtraOption(List<String> flags, int index) {
    final flag = flags[index];
    if (flag == '-E' || flag == '--extra-compiler-option') {
      return index + 1 < flags.length ? flags[index + 1] : null;
    }
    if (flag.startsWith('--extra-compiler-option=')) {
      return flag.substring('--extra-compiler-option='.length);
    }
    if (flag.startsWith('-E') && flag.length > 2) {
      final value = flag.substring(2);
      return value.startsWith('=') ? value.substring(1) : value;
    }
    return null;
  }

  /// Compiles [sourceFile] for [runtime] into [outputDir].
  ///
  /// For [TargetRuntime.jit], no compilation is performed and an immediate
  /// success [CompilationResult] pointing to [sourceFile] is returned.
  Future<CompilationResult> compile({
    required File sourceFile,
    required TargetRuntime runtime,
    Directory? outputDir,
    List<String> compilerFlags = const [],
    String? workingDirectory,
    bool useCache = true,
  }) async {
    final normalizedSource = p.normalize(sourceFile.absolute.path);

    final sdkError = sdk.explicitSdkError;
    if (sdkError != null) {
      return CompilationResult(
        success: false,
        runtime: runtime,
        sourcePath: normalizedSource,
        compilationDuration: Duration.zero,
        stdout: '',
        stderr: sdkError,
        exitCode: 1,
      );
    }

    if (runtime == TargetRuntime.jit) {
      return CompilationResult(
        success: true,
        runtime: runtime,
        sourcePath: normalizedSource,
        artifactPath: normalizedSource,
        runnerScriptPath: null,
        compilationDuration: Duration.zero,
        stdout: '',
        stderr: '',
        exitCode: 0,
      );
    }

    final dartExe = sdk.dartExecutable;
    if (dartExe == null) {
      return CompilationResult(
        success: false,
        runtime: runtime,
        sourcePath: normalizedSource,
        compilationDuration: Duration.zero,
        stdout: '',
        stderr: 'Error: Dart SDK executable not found on PATH or DART_SDK.',
        exitCode: 1,
      );
    }

    final baseName = p.basenameWithoutExtension(sourceFile.path);
    final resolvedFlags = effectiveFlags(runtime, compilerFlags);
    final resolvedPkgConfig =
        sdk.packageConfigPath ??
        p.join(
          workingDirectory ?? Directory.current.path,
          '.dart_tool',
          'package_config.json',
        );
    final targetDir =
        outputDir ??
        Directory(
          p.join(
            '.dart_tool',
            'bench_press',
            'build',
            runtime.name,
            _buildConfigHash(
              sourcePath: normalizedSource,
              dartExe: dartExe,
              packageConfigPath: resolvedPkgConfig,
              resolvedFlags: resolvedFlags,
            ),
          ),
        );
    await targetDir.create(recursive: true);
    final (args, artifactPath, runnerPath) = _buildCompilerArgs(
      runtime: runtime,
      sourcePath: normalizedSource,
      outputDir: targetDir.path,
      baseName: baseName,
      resolvedFlags: resolvedFlags,
    );

    final expectedRunnerPath = switch (runtime) {
      TargetRuntime.wasm => p.normalize(
        p.join(targetDir.path, '$baseName.run.mjs'),
      ),
      TargetRuntime.js => p.normalize(
        p.join(targetDir.path, '$baseName.node.cjs'),
      ),
      _ => runnerPath,
    };

    final currentManifest = _computeCacheManifest(
      sourceFile: sourceFile,
      runtime: runtime,
      compilerFlags: resolvedFlags,
      dartExe: dartExe,
      workingDirectory: workingDirectory,
    );
    final cacheKeyFile = File('$artifactPath.cache_key');

    if (useCache &&
        File(artifactPath).existsSync() &&
        (expectedRunnerPath == null || File(expectedRunnerPath).existsSync()) &&
        (runnerPath == null || File(runnerPath).existsSync()) &&
        cacheKeyFile.existsSync() &&
        cacheKeyFile.readAsStringSync() == currentManifest) {
      return CompilationResult(
        success: true,
        runtime: runtime,
        sourcePath: normalizedSource,
        artifactPath: artifactPath,
        runnerScriptPath: expectedRunnerPath,
        compilationDuration: Duration.zero,
        stdout: '',
        stderr: '',
        exitCode: 0,
        cacheHit: true,
        compilerFlags: resolvedFlags,
      );
    }

    final stopwatch = Stopwatch()..start();
    try {
      final processResult = await Process.run(
        dartExe,
        args,
        workingDirectory: workingDirectory,
      );
      stopwatch.stop();

      final success = processResult.exitCode == 0;
      if (success) {
        _writeRunnerIfNeeded(
          runtime: runtime,
          outputDir: targetDir.path,
          baseName: baseName,
          runnerPath: runnerPath,
        );
        cacheKeyFile.writeAsStringSync(currentManifest);
      }

      return CompilationResult(
        success: success,
        runtime: runtime,
        sourcePath: normalizedSource,
        artifactPath: success ? artifactPath : null,
        runnerScriptPath: success ? expectedRunnerPath : null,
        compilationDuration: stopwatch.elapsed,
        stdout: processResult.stdout.toString(),
        stderr: processResult.stderr.toString(),
        exitCode: processResult.exitCode,
        compilerFlags: resolvedFlags,
      );
    } on Object catch (e) {
      stopwatch.stop();
      return CompilationResult(
        success: false,
        runtime: runtime,
        sourcePath: normalizedSource,
        compilationDuration: stopwatch.elapsed,
        stdout: '',
        stderr: 'Compiler execution failed: $e',
        exitCode: 1,
        compilerFlags: resolvedFlags,
      );
    }
  }

  void _writeRunnerIfNeeded({
    required TargetRuntime runtime,
    required String outputDir,
    required String baseName,
    required String? runnerPath,
  }) {
    if (runtime == TargetRuntime.wasm) {
      _writeWasmRunner(
        outputDir: outputDir,
        baseName: baseName,
        loaderPath: runnerPath!,
      );
    } else if (runtime == TargetRuntime.js) {
      // `dart compile js` output assumes a browser (or worker) global scope and
      // feature-detects microtask/timer scheduling off the bare `self` global —
      // present in browsers/workers, absent in Node.js. Any benchmark that
      // genuinely suspends on `await` (not just trampolines through synchronous
      // work) hits that scheduler, throws `ReferenceError: self is not
      // defined`, and the resulting rejected Future is dropped silently (no
      // crash, no telemetry).
      //
      // Separately, the compiled output invokes `main` with a hardcoded empty
      // arguments array (`dartMainRunner(s,[])`) — CLI args like `--target js`
      // or `--trials N` never reach Dart's `main(args)` no matter what's passed
      // on the command line. `dartMainRunner` is dart2js's documented embedder
      // hook for this: if defined as a global before the compiled script runs,
      // dart2js calls it instead of invoking `main` directly, letting us supply
      // the real args ourselves.
      //
      // `.node.cjs` is used instead of `.node.js` so Node.js treats the script
      // unconditionally as CommonJS, even inside packages configured with
      // `"type": "module"`.
      final compiledFileName = p.basename(runnerPath!);
      final jsRunnerPath = p.normalize(p.join(outputDir, '$baseName.node.cjs'));
      final encodedCompiledFile = jsonEncode('./$compiledFileName');
      File(jsRunnerPath).writeAsStringSync('''
process.on('unhandledRejection', (err) => {
  console.error(err);
  process.exit(1);
});

if (typeof self === 'undefined') {
  globalThis.self = globalThis;
}
globalThis.dartMainRunner = (main, _ignoredArgs) => {
  try {
    main(process.argv.slice(2));
  } catch (err) {
    console.error(err);
    process.exit(1);
  }
};
require($encodedCompiledFile);
''');
    }
  }

  static String _buildConfigHash({
    required String sourcePath,
    required String dartExe,
    required String? packageConfigPath,
    required List<String> resolvedFlags,
  }) {
    final parts = <String>[
      sourcePath,
      dartExe,
      packageConfigPath ?? '',
      ...resolvedFlags,
    ];
    var h1 = 0x811c9dc5;
    var h2 = 0x9e3779b9;
    for (final part in parts) {
      final bytes = utf8.encode(part);
      h1 = _fnv1aStep(h1, bytes.length);
      h2 = _fnv1aStep(h2, bytes.length ^ 0xa5);
      for (final byte in bytes) {
        h1 = _fnv1aStep(h1, byte);
        h2 = _fnv1aStep(h2, byte ^ 0x5a);
      }
    }
    return '${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}';
  }

  static int _fnv1aStep(int hash, int value) =>
      ((hash ^ value) * 0x01000193) & 0xffffffff;

  String _computeCacheManifest({
    required File sourceFile,
    required TargetRuntime runtime,
    required List<String> compilerFlags,
    required String dartExe,
    String? workingDirectory,
  }) {
    final buffer = StringBuffer()
      ..writeln('runtime:${runtime.name}')
      ..writeln('dartExe:$dartExe');

    void addFileStat(String label, File file) {
      if (!file.existsSync()) return;
      try {
        final stat = file.statSync();
        buffer.writeln(
          '$label:${stat.modified.microsecondsSinceEpoch}:${stat.size}',
        );
      } on FileSystemException {
        // Ignore inaccessible files.
      }
    }

    addFileStat('dartExeStat', File(dartExe));
    for (final flag in compilerFlags) {
      buffer.writeln('flag:$flag');
    }

    final baseDir = workingDirectory ?? Directory.current.path;
    final pkgConfigPath =
        sdk.packageConfigPath ??
        p.join(baseDir, '.dart_tool', 'package_config.json');
    addFileStat('pkgConfig', File(pkgConfigPath));

    final dartFiles = <String, File>{
      p.normalize(sourceFile.absolute.path): sourceFile,
    };
    _collectDartFiles(Directory(p.join(baseDir, 'lib')), dartFiles);
    _collectDartFiles(sourceFile.parent, dartFiles);

    final sortedPaths = dartFiles.keys.toList()..sort();
    for (final path in sortedPaths) {
      addFileStat(path, dartFiles[path]!);
    }

    return buffer.toString();
  }

  void _collectDartFiles(Directory dir, Map<String, File> out) {
    if (!dir.existsSync()) return;
    try {
      for (final entity in dir.listSync(recursive: true, followLinks: false)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          out[p.normalize(entity.absolute.path)] = entity;
        }
      }
    } on FileSystemException {
      // Ignore inaccessible directories.
    }
  }

  /// `dart compile wasm` emits a bare loader module (`compile`/
  /// `compileStreaming` exports) — running it directly with Node does
  /// nothing, since nothing in it calls `instantiate`/`invokeMain`. Node.js
  /// benchmarks need that boilerplate wired up explicitly, so this writes a
  /// small `.run.mjs` next to the loader that does the compile → instantiate
  /// → invokeMain dance and forwards CLI args, and returns its path for use
  /// as the actual runner script.
  String _writeWasmRunner({
    required String outputDir,
    required String baseName,
    required String loaderPath,
  }) {
    final wasmFileName = '$baseName.wasm';
    final loaderFileName = p.basename(loaderPath);
    final runnerPath = p.normalize(p.join(outputDir, '$baseName.run.mjs'));
    final encodedLoaderFile = jsonEncode(loaderFileName);
    final encodedWasmFile = jsonEncode(wasmFileName);
    File(runnerPath).writeAsStringSync('''
import { readFile } from 'node:fs/promises';

process.on('unhandledRejection', (err) => {
  console.error(err);
  process.exit(1);
});

try {
  const init = await import(new URL($encodedLoaderFile, import.meta.url).href);
  const bytes = await readFile(new URL($encodedWasmFile, import.meta.url));
  const compiledApp = await init.compile(bytes);
  const instantiatedApp = await compiledApp.instantiate({});
  await instantiatedApp.invokeMain(...process.argv.slice(2));
} catch (err) {
  console.error(err);
  process.exit(1);
}
''');
    return runnerPath;
  }

  (List<String> args, String artifactPath, String? runnerPath)
  _buildCompilerArgs({
    required TargetRuntime runtime,
    required String sourcePath,
    required String outputDir,
    required String baseName,
    required List<String> resolvedFlags,
  }) {
    final pkgConfig = sdk.packageConfigPath;
    final pkgFlag = pkgConfig != null ? ['--packages=$pkgConfig'] : <String>[];

    switch (runtime) {
      case TargetRuntime.jit:
        return (<String>[], sourcePath, null);

      case TargetRuntime.aot:
        final exeExt = Platform.isWindows ? '.exe' : '';
        final outPath = p.normalize(p.join(outputDir, '$baseName$exeExt'));
        final args = <String>[
          'compile',
          'exe',
          ...pkgFlag,
          ...resolvedFlags,
          sourcePath,
          '-o',
          outPath,
        ];
        return (args, outPath, null);

      case TargetRuntime.wasm:
        final wasmPath = p.normalize(p.join(outputDir, '$baseName.wasm'));
        final mjsPath = p.normalize(p.join(outputDir, '$baseName.mjs'));
        final args = <String>[
          'compile',
          'wasm',
          ...pkgFlag,
          ...resolvedFlags,
          sourcePath,
          '-o',
          wasmPath,
        ];
        return (args, wasmPath, mjsPath);

      case TargetRuntime.js:
        final jsPath = p.normalize(p.join(outputDir, '$baseName.js'));
        final args = <String>[
          'compile',
          'js',
          ...pkgFlag,
          ...resolvedFlags,
          sourcePath,
          '-o',
          jsPath,
        ];
        return (args, jsPath, jsPath);
    }
  }
}
