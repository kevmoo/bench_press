import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// The resolved external JavaScript/WebAssembly host engine.
enum JsEngineKind() {
  /// Node.js runtime (`node`).
  node,

  /// V8 standalone shell (`d8`).
  d8,
}

/// Represents a supported benchmark compilation and execution runtime target.
enum TargetRuntime(
  /// The canonical CLI name for this runtime target.
  final String name,
) {
  /// Dart VM Just-In-Time execution (standard `dart run` or in-isolate).
  jit('jit'),

  /// Ahead-Of-Time native compiled executable (`dart compile exe`).
  aot('aot'),

  /// WebAssembly Garbage Collection compiled artifact
  /// (`dart compile wasm -O2`).
  wasm('wasm'),

  /// JavaScript compiled artifact (`dart compile js -O4`).
  js('js');

  /// Attempts to parse a runtime target from [name].
  static TargetRuntime? tryParse(String name) {
    final lower = name.trim().toLowerCase();
    for (final target in TargetRuntime.values) {
      if (target.name == lower) return target;
    }
    return null;
  }

  /// Parses a collection of raw CLI target arguments or comma-separated tokens.
  ///
  /// Supports `'all'` to select all available targets.
  static List<TargetRuntime> parseTargets(List<String> rawTokens) {
    final results = <TargetRuntime>{};
    for (final token in rawTokens) {
      _parseTokenInto(token, results);
    }
    return results.isEmpty ? [TargetRuntime.jit] : results.toList();
  }

  static void _parseTokenInto(String token, Set<TargetRuntime> results) {
    for (final part in token.split(',')) {
      final clean = part.trim().toLowerCase();
      if (clean.isEmpty) continue;
      if (clean == 'all') {
        results.addAll(TargetRuntime.values);
      } else {
        final target = tryParse(clean);
        if (target == null) {
          throw FormatException(
            'Unknown target runtime "$part". Expected one of: '
            '${TargetRuntime.values.map((t) => t.name).join(", ")}, all',
          );
        }
        results.add(target);
      }
    }
  }

  @override
  String toString() => name;
}

/// Provides reliable, cross-platform discovery of the Dart SDK and external
/// runtime engines (Node.js, D8).
final class const DartSdk({
  /// Custom override path to the Dart SDK root directory.
  final String? customSdkPath,

  /// Custom override path to the D8 executable.
  final String? customD8Path,

  /// Custom override path to the Node.js executable.
  final String? customNodePath,

  /// Custom environment variable map override.
  final Map<String, String>? environment,
}) {
  /// Returns a copy of this [DartSdk] with the specified fields updated.
  DartSdk copyWith({
    String? customSdkPath,
    String? customD8Path,
    String? customNodePath,
    Map<String, String>? environment,
  }) => DartSdk(
    customSdkPath: customSdkPath ?? this.customSdkPath,
    customD8Path: customD8Path ?? this.customD8Path,
    customNodePath: customNodePath ?? this.customNodePath,
    environment: environment ?? this.environment,
  );

  Map<String, String> get _env => environment ?? Platform.environment;

  /// Returns the resolved absolute path to the active Dart SDK root directory,
  /// or `null` if no valid SDK can be identified.
  String? get sdkPath {
    if (customSdkPath != null) {
      if (isValidSdkPath(customSdkPath!)) {
        return p.normalize(p.absolute(customSdkPath!));
      }
      return null;
    }

    final fromEnv = _env['DART_SDK'];
    if (fromEnv != null && isValidSdkPath(fromEnv)) {
      return p.normalize(p.absolute(fromEnv));
    }

    if (environment == null) {
      final fromResolvedExe = _probeResolvedExecutable();
      if (fromResolvedExe != null) {
        return fromResolvedExe;
      }
    }

    final fromPath = _probePathForSdk();
    if (fromPath != null) {
      return fromPath;
    }

    final flutterRoot = _env['FLUTTER_ROOT'];
    if (flutterRoot != null) {
      final flutterSdk = p.join(flutterRoot, 'bin', 'cache', 'dart-sdk');
      if (isValidSdkPath(flutterSdk)) {
        return p.normalize(p.absolute(flutterSdk));
      }
    }

    return null;
  }

  /// Resolves the active package_config.json path, if available.
  String? get packageConfigPath {
    final pkgConfigUri = Platform.packageConfig;
    if (pkgConfigUri != null && pkgConfigUri.isNotEmpty) {
      try {
        final path = Uri.parse(pkgConfigUri).toFilePath();
        if (File(path).existsSync()) {
          return p.normalize(p.absolute(path));
        }
      } on Object {
        // Ignore URI parsing errors
      }
    }
    final localConfig = File(p.join('.dart_tool', 'package_config.json'));
    if (localConfig.existsSync()) {
      return p.normalize(localConfig.absolute.path);
    }
    return null;
  }

  /// Returns the path to the `dart` (or `dart.exe`) executable binary.
  String? get dartExecutable {
    final sdk = sdkPath;
    if (sdk != null) {
      final exeName = Platform.isWindows ? 'dart.exe' : 'dart';
      final candidate = p.join(sdk, 'bin', exeName);
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    // An explicitly configured SDK is authoritative. Falling back to PATH here
    // would quietly benchmark a different SDK than the caller asked for, and
    // nothing downstream can tell the two apart.
    if (customSdkPath != null) {
      return null;
    }
    return findExecutable('dart');
  }

  /// Describes why an explicitly configured [customSdkPath] could not be
  /// used, or `null` when no explicit path was given or it resolved fine.
  ///
  /// Callers should surface this instead of reporting a generic "SDK not
  /// found", which misdirects to PATH and `DART_SDK` when the real problem is
  /// the configured path.
  String? get explicitSdkError {
    final configured = customSdkPath;
    if (configured == null) return null;
    if (!isValidSdkPath(configured)) {
      return 'Configured Dart SDK path is not a valid SDK root: $configured';
    }
    final exeName = Platform.isWindows ? 'dart.exe' : 'dart';
    final root = p.normalize(p.absolute(configured));
    final candidate = p.join(root, 'bin', exeName);
    if (!File(candidate).existsSync()) {
      return 'Configured Dart SDK is missing its executable: $candidate';
    }
    return null;
  }

  /// Returns the path to the `node` (or `nodejs`) executable, resolving via
  /// custom path, `NODE_PATH` environment variable, system PATH, or standard
  /// local installation directories.
  String? get nodeExecutable {
    if (customNodePath != null) {
      if (File(customNodePath!).existsSync()) {
        return p.normalize(p.absolute(customNodePath!));
      }
      return null;
    }

    final nodeEnv =
        _env['NODE_EXECUTABLE'] ?? _env['NODE_BINARY'] ?? _env['NODE_PATH'];
    if (nodeEnv != null && nodeEnv.isNotEmpty) {
      final file = File(nodeEnv);
      if (file.existsSync()) {
        return p.normalize(p.absolute(nodeEnv));
      }
    }

    final exe = findExecutable('node') ?? findExecutable('nodejs');
    if (exe != null) return exe;
    final home = _env['HOME'] ?? _env['USERPROFILE'];
    if (home != null) {
      final candidates = [
        p.join(home, '.local', 'share', 'mise', 'shims', 'node'),
        p.join(
          home,
          '.local',
          'share',
          'mise',
          'installs',
          'node',
          '24',
          'bin',
          'node',
        ),
        p.join(home, '.nvm', 'current', 'bin', 'node'),
      ];
      for (final candidate in candidates) {
        if (File(candidate).existsSync()) {
          return p.normalize(p.absolute(candidate));
        }
      }
    }
    return null;
  }

  /// Returns the path to the `d8` executable, resolving via custom path,
  /// `D8_PATH` environment variable, Dart SDK auto-probing, or system PATH.
  String? get d8Executable {
    if (customD8Path != null) {
      if (File(customD8Path!).existsSync()) {
        return p.normalize(p.absolute(customD8Path!));
      }
      return null;
    }

    final d8Env = _env['D8_PATH'];
    if (d8Env != null && d8Env.isNotEmpty) {
      final file = File(d8Env);
      if (file.existsSync()) {
        return p.normalize(p.absolute(d8Env));
      }
    }

    final sdk = sdkPath;
    if (sdk != null) {
      final probed = _probeD8UnderSdk(sdk);
      if (probed != null) return probed;
    }

    return findExecutable('d8');
  }

  String? _probeD8UnderSdk(String sdk) {
    final exeName = Platform.isWindows ? 'd8.exe' : 'd8';
    final candidates = [
      p.join(sdk, 'bin', 'resources', 'dart2wasm', exeName),
      p.join(sdk, 'out', 'ReleaseX64', exeName),
      p.join(sdk, 'out', 'ReleaseARM64', exeName),
      p.join(p.dirname(sdk), exeName),
      p.join(p.dirname(sdk), 'ReleaseX64', exeName),
      p.join(p.dirname(sdk), 'ReleaseARM64', exeName),
    ];
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return p.normalize(p.absolute(candidate));
      }
    }
    return null;
  }

  /// Whether a suitable WebAssembly runner (Node.js or D8) is available.
  bool get hasWasmRunner => nodeExecutable != null || d8Executable != null;

  /// Whether a suitable JavaScript runner (Node.js or D8) is available.
  bool get hasJsRunner => nodeExecutable != null || d8Executable != null;

  /// Resolves the active JS/Wasm host engine (`node` or `d8`) and its
  /// executable path, honoring explicit `--d8-path` / `--node-path` precedence.
  ///
  /// Returns `null` if neither Node.js nor D8 is available.
  ({JsEngineKind kind, String executable})? resolveJsEngine() {
    final preferD8 = customD8Path != null && customNodePath == null;
    final d8 = d8Executable;
    if (d8 != null && preferD8) {
      return (kind: JsEngineKind.d8, executable: d8);
    }
    final node = nodeExecutable;
    if (node != null) {
      return (kind: JsEngineKind.node, executable: node);
    }
    if (d8 != null) {
      return (kind: JsEngineKind.d8, executable: d8);
    }
    return null;
  }

  static const Duration _defaultEngineProbeTimeout = Duration(seconds: 3);

  static final RegExp _nodeVersionPattern = RegExp(
    r'^(?:node\s+)?(v\d+(?:\.\d+)*(?:[-+][^\s]*)?)$',
    caseSensitive: false,
  );

  static final RegExp _d8VersionPattern = RegExp(
    r'^(?:(?:d8|v8)\s+(?:version\s+)?)?(\d+(?:\.\d+)*(?:\s*\([^)]*\))?)$',
    caseSensitive: false,
  );

  /// Parses raw version output from `node -v` or `d8 --version` into a
  /// normalized identifier (e.g. `'node v24.23.0'` or `'d8 15.7.111'`),
  /// returning `null` if [rawOutput] does not match a recognized version line.
  static String? parseJsEngineVersion(JsEngineKind kind, String rawOutput) {
    final firstLine = _firstNonEmptyLine(rawOutput);
    if (firstLine == null) return null;
    return switch (kind) {
      JsEngineKind.node => _matchEngineVersion(
        _nodeVersionPattern,
        firstLine,
        'node',
      ),
      JsEngineKind.d8 => _matchEngineVersion(
        _d8VersionPattern,
        firstLine,
        'd8',
      ),
    };
  }

  static String? _firstNonEmptyLine(String rawOutput) {
    for (final line in LineSplitter.split(rawOutput)) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }

  static String? _matchEngineVersion(
    RegExp pattern,
    String line,
    String prefix,
  ) {
    final match = pattern.firstMatch(line);
    if (match == null) return null;
    return '$prefix ${match.group(1)!}';
  }

  /// Probes the version of a JS/Wasm host engine (`node -v` or
  /// `d8 --version`), returning `null` on error, unrecognized output, or
  /// timeout.
  static Future<String?> probeJsEngineVersion(
    JsEngineKind kind,
    String executable, {
    Duration timeout = _defaultEngineProbeTimeout,
  }) async {
    final args = switch (kind) {
      JsEngineKind.node => const ['-v'],
      JsEngineKind.d8 => const ['--version'],
    };
    Process? process;
    try {
      process = await Process.start(executable, args);
      const decoder = Utf8Decoder(allowMalformed: true);
      final stdoutFuture = process.stdout
          .transform(decoder)
          .join()
          .catchError((Object _) => '');
      final stderrFuture = process.stderr
          .transform(decoder)
          .join()
          .catchError((Object _) => '');
      unawaited(process.stdin.close().catchError((Object _) {}));
      final exitCode = await process.exitCode.timeout(timeout);
      final stdoutText = await stdoutFuture.timeout(timeout);
      final stderrText = await stderrFuture.timeout(timeout);
      if (exitCode != 0) return null;
      final raw = stdoutText.trim().isNotEmpty ? stdoutText : stderrText;
      return parseJsEngineVersion(kind, raw);
    } on Object {
      process?.kill();
      return null;
    }
  }

  /// Checks whether prerequisites for executing [runtime] are satisfied.
  bool isRuntimeAvailable(TargetRuntime runtime) => switch (runtime) {
    TargetRuntime.jit => dartExecutable != null,
    TargetRuntime.aot => dartExecutable != null,
    TargetRuntime.wasm => dartExecutable != null && hasWasmRunner,
    TargetRuntime.js => dartExecutable != null && hasJsRunner,
  };

  /// Locates an executable binary by [name] across the directories in PATH.
  String? findExecutable(String name) {
    final pathVar = _env['PATH'];
    if (pathVar == null || pathVar.isEmpty) return null;

    final separator = Platform.isWindows ? ';' : ':';
    final entries = pathVar.split(separator);

    final extensions = Platform.isWindows
        ? const ['', '.exe', '.bat', '.cmd']
        : const [''];

    for (final entry in entries) {
      final trimmed = entry.trim();
      if (trimmed.isEmpty) continue;

      for (final ext in extensions) {
        final candidate = p.join(trimmed, '$name$ext');
        final file = File(candidate);
        if (file.existsSync()) {
          return p.normalize(p.absolute(candidate));
        }
      }
    }
    return null;
  }

  /// Validates whether [candidatePath] satisfies standard Dart SDK layout.
  static bool isValidSdkPath(String candidatePath) {
    try {
      final dir = Directory(candidatePath);
      if (!dir.existsSync()) return false;

      final binDir = Directory(p.join(candidatePath, 'bin'));
      if (!binDir.existsSync()) return false;

      final dartBin = File(p.join(binDir.path, 'dart'));
      final dartExe = File(p.join(binDir.path, 'dart.exe'));
      if (!dartBin.existsSync() && !dartExe.existsSync()) {
        return false;
      }

      final hasLibInternal = Directory(
        p.join(candidatePath, 'lib', '_internal'),
      ).existsSync();
      final hasLibrariesJson = File(
        p.join(candidatePath, 'lib', 'libraries.json'),
      ).existsSync();
      final hasVersion = File(p.join(candidatePath, 'version')).existsSync();

      return hasLibInternal || hasLibrariesJson || hasVersion;
    } on Object {
      return false;
    }
  }

  String? _probeResolvedExecutable() {
    try {
      final resolved = Platform.resolvedExecutable;
      if (resolved.isNotEmpty) {
        final candidate = p.dirname(p.dirname(resolved));
        if (isValidSdkPath(candidate)) {
          return p.normalize(p.absolute(candidate));
        }
      }
    } on Object {
      // Ignore resolution errors
    }
    return null;
  }

  String? _probePathForSdk() {
    final dartPath = findExecutable('dart');
    if (dartPath == null) return null;

    try {
      final resolvedDart = File(dartPath).resolveSymbolicLinksSync();
      final candidateSdk = p.dirname(p.dirname(resolvedDart));
      if (isValidSdkPath(candidateSdk)) {
        return p.normalize(p.absolute(candidateSdk));
      }

      final flutterSdk = p.join(candidateSdk, 'bin', 'cache', 'dart-sdk');
      if (isValidSdkPath(flutterSdk)) {
        return p.normalize(p.absolute(flutterSdk));
      }
    } on Object {
      // Ignore symlink resolution errors
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DartSdk &&
          runtimeType == other.runtimeType &&
          customSdkPath == other.customSdkPath &&
          customD8Path == other.customD8Path &&
          customNodePath == other.customNodePath &&
          _mapsEqual(environment, other.environment);

  @override
  int get hashCode => Object.hash(
    customSdkPath,
    customD8Path,
    customNodePath,
    environment != null
        ? Object.hashAllUnordered(
            environment!.entries.map((e) => Object.hash(e.key, e.value)),
          )
        : null,
  );

  static bool _mapsEqual(Map<String, String>? a, Map<String, String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (a[key] != b[key]) return false;
    }
    return true;
  }
}
