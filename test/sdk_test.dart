import 'dart:io';

import 'package:bench_press/src/cli/sdk.dart';
import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/scaffolding.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;

void main() {
  group('TargetRuntime & Parsing', () {
    test('tryParse parses standard target names case-insensitively', () {
      check(TargetRuntime.tryParse('jit')).equals(TargetRuntime.jit);
      check(TargetRuntime.tryParse('JIT')).equals(TargetRuntime.jit);
      check(TargetRuntime.tryParse('aot')).equals(TargetRuntime.aot);
      check(TargetRuntime.tryParse('wasm')).equals(TargetRuntime.wasm);
      check(TargetRuntime.tryParse('js')).equals(TargetRuntime.js);
      check(TargetRuntime.tryParse('unknown')).isNull;
    });

    test('parseTargets parses comma-separated tokens and all keyword', () {
      final targets = TargetRuntime.parseTargets(['jit', 'aot,wasm', 'js']);
      check(targets).deepEquals([
        TargetRuntime.jit,
        TargetRuntime.aot,
        TargetRuntime.wasm,
        TargetRuntime.js,
      ]);

      final allTargets = TargetRuntime.parseTargets(['all']);
      check(allTargets).deepEquals(TargetRuntime.values);

      final defaultTargets = TargetRuntime.parseTargets([]);
      check(defaultTargets).deepEquals([TargetRuntime.jit]);

      check(() => TargetRuntime.parseTargets(['invalid_target']))
          .throws<FormatException>();
    });
    test('TargetRuntime toString returns canonical name', () {
      check(TargetRuntime.jit.toString()).equals('jit');
      check(TargetRuntime.aot.toString()).equals('aot');
      check(TargetRuntime.wasm.toString()).equals('wasm');
      check(TargetRuntime.js.toString()).equals('js');
    });

    test('parseTargets handles empty parts and whitespace', () {
      final targets = TargetRuntime.parseTargets([' jit , , aot ']);
      check(targets).deepEquals([TargetRuntime.jit, TargetRuntime.aot]);
    });
  });

  group('DartSdk Discovery & Utilities', () {
    test('probes FLUTTER_ROOT when DART_SDK is absent', () async {
      await d.dir('bin/cache/dart-sdk', [
        d.file('version', '3.14.0\n'),
        d.dir('bin', [d.file('dart', '')]),
      ]).create();

      final sdk = DartSdk(environment: {'FLUTTER_ROOT': d.sandbox, 'PATH': ''});
      check(sdk.sdkPath).isNotNull();
      check(sdk.sdkPath!).contains('dart-sdk');
    });

    test('packageConfigPath resolves active config or fallback', () {
      const sdk = DartSdk();
      final configPath = sdk.packageConfigPath;
      if (configPath != null) {
        check(File(configPath).existsSync()).isTrue;
      }
    });

    test('runner getters detect node and d8 on PATH', () async {
      await d.file('node', '').create();
      await d.file('d8', '').create();

      final sdk = DartSdk(environment: {'PATH': d.sandbox});
      check(sdk.nodeExecutable).isNotNull();
      check(sdk.d8Executable).isNotNull();
      check(sdk.hasWasmRunner).isTrue;
      check(sdk.hasJsRunner).isTrue;
    });

    test('isValidSdkPath accurately validates directory structures', () async {
      check(DartSdk.isValidSdkPath(d.sandbox)).isFalse;

      await d.dir('bin').create();
      check(DartSdk.isValidSdkPath(d.sandbox)).isFalse;

      await d.file('bin/dart', '').create();
      check(DartSdk.isValidSdkPath(d.sandbox)).isFalse;

      await d.file('version', '3.14.0\n').create();
      check(DartSdk.isValidSdkPath(d.sandbox)).isTrue;
    });

    test('customSdkPath override takes precedence when valid', () async {
      await _createMockSdkInSandbox();

      final sdk = DartSdk(customSdkPath: d.sandbox);
      check(sdk.sdkPath)
          .equals(p.normalize(Directory(d.sandbox).absolute.path));
      check(sdk.dartExecutable).isNotNull();
    });

    test('invalid customSdkPath does not silently fall back to PATH', () async {
      // A real SDK on PATH, so the pre-fix fallback would have found one
      // and reported success while measuring the wrong SDK.
      await _createMockSdkInSandbox();

      final sdk = DartSdk(
        customSdkPath: p.join(d.sandbox, 'does_not_exist'),
        environment: {'PATH': p.join(d.sandbox, 'bin')},
      );

      check(sdk.sdkPath).isNull;
      check(sdk.dartExecutable).isNull;
      check(sdk.explicitSdkError).isNotNull();
    });

    test(
      'customSdkPath missing its executable reports the real cause',
      () async {
        await d.dir('bin').create();
        await d.file('version', '3.14.0\n').create();

        final sdk = DartSdk(customSdkPath: d.sandbox);

        check(sdk.dartExecutable).isNull;
        check(sdk.explicitSdkError).isNotNull();
      },
    );

    test('explicitSdkError is null when no explicit path was given', () async {
      await _createMockSdkInSandbox();

      check(DartSdk(environment: {'DART_SDK': d.sandbox}).explicitSdkError)
          .isNull;
      check(DartSdk(customSdkPath: d.sandbox).explicitSdkError).isNull;
    });

    test('environment map override probes DART_SDK and PATH', () async {
      await _createMockSdkInSandbox();

      final sdk = DartSdk(environment: {'DART_SDK': d.sandbox});
      check(sdk.sdkPath)
          .equals(p.normalize(Directory(d.sandbox).absolute.path));
    });

    test('findExecutable searches directories in PATH', () async {
      await d.file('custom_runner', '').create();
      final dummyExe = File(d.path('custom_runner'));

      final sdk = DartSdk(environment: {'PATH': d.sandbox});
      final found = sdk.findExecutable('custom_runner');
      check(found).equals(p.normalize(dummyExe.absolute.path));

      final notFound = sdk.findExecutable('non_existent_binary');
      check(notFound).isNull;
    });

    test('current environment resolves active Dart SDK', () {
      const sdk = DartSdk();
      check(sdk.dartExecutable).isNotNull();
      check(sdk.isRuntimeAvailable(TargetRuntime.jit)).isTrue;
      check(sdk.isRuntimeAvailable(TargetRuntime.aot)).isTrue;
    });

    test('customD8Path and customNodePath resolve when files exist', () async {
      await d.file('my_d8', '').create();
      await d.file('my_node', '').create();
      final d8File = File(d.path('my_d8'));
      final nodeFile = File(d.path('my_node'));

      final sdk = DartSdk(
        customD8Path: d8File.path,
        customNodePath: nodeFile.path,
        environment: {'PATH': ''},
      );

      check(sdk.d8Executable).equals(p.normalize(d8File.absolute.path));
      check(sdk.nodeExecutable).equals(p.normalize(nodeFile.absolute.path));
      check(sdk.hasWasmRunner).isTrue;
      check(sdk.hasJsRunner).isTrue;
    });

    test(
      'customD8Path and customNodePath return null when file does not exist',
      () async {
        await d.dir('bin', [d.file('d8', ''), d.file('node', '')]).create();

        final sdk = DartSdk(
          customD8Path: d.path('ghost_d8'),
          customNodePath: d.path('ghost_node'),
          environment: {'PATH': d.path('bin')},
        );

        check(sdk.d8Executable).isNull;
        check(sdk.nodeExecutable).isNull;
        check(sdk.hasWasmRunner).isFalse;
        check(sdk.hasJsRunner).isFalse;
      },
    );

    test(
      'customD8Path and customNodePath take precedence over env and PATH',
      () async {
        await d.file('custom_d8', '').create();
        await d.file('env_d8', '').create();
        await d.file('custom_node', '').create();
        await d.file('env_node', '').create();
        await d.dir('path_bin', [
          d.file('d8', ''),
          d.file('node', ''),
        ]).create();

        final customD8 = File(d.path('custom_d8'));
        final customNode = File(d.path('custom_node'));

        final sdk = DartSdk(
          customD8Path: customD8.path,
          customNodePath: customNode.path,
          environment: {
            'D8_PATH': d.path('env_d8'),
            'NODE_PATH': d.path('env_node'),
            'PATH': d.path('path_bin'),
          },
        );

        check(sdk.d8Executable).equals(p.normalize(customD8.absolute.path));
        check(sdk.nodeExecutable).equals(p.normalize(customNode.absolute.path));
      },
    );

    test(
      'D8_PATH and NODE_PATH environment variables resolve when files exist',
      () async {
        await d.file('env_d8', '').create();
        await d.file('env_node', '').create();
        final d8File = File(d.path('env_d8'));
        final nodeFile = File(d.path('env_node'));

        final sdk = DartSdk(
          environment: {
            'D8_PATH': d8File.path,
            'NODE_PATH': nodeFile.path,
            'PATH': '',
          },
        );

        check(sdk.d8Executable).equals(p.normalize(d8File.absolute.path));
        check(sdk.nodeExecutable).equals(p.normalize(nodeFile.absolute.path));
      },
    );

    test('D8_PATH and NODE_PATH fall back when files do not exist', () async {
      await d.dir('bin', [d.file('d8', ''), d.file('node', '')]).create();
      final pathD8 = File(d.path('bin/d8'));
      final pathNode = File(d.path('bin/node'));

      final sdk = DartSdk(
        environment: {
          'D8_PATH': d.path('nonexistent_d8'),
          'NODE_PATH': d.path('nonexistent_node'),
          'PATH': d.path('bin'),
        },
      );

      check(sdk.d8Executable).equals(p.normalize(pathD8.absolute.path));
      check(sdk.nodeExecutable).equals(p.normalize(pathNode.absolute.path));
    });

    test('auto-probes d8 at <sdkPath>/bin/resources/dart2wasm/d8', () async {
      await _createMockSdkInSandbox();
      final exeName = Platform.isWindows ? 'd8.exe' : 'd8';
      await d.dir('bin/resources/dart2wasm', [d.file(exeName, '')]).create();
      final d8File = File(d.path('bin/resources/dart2wasm/$exeName'));

      final sdk = DartSdk(customSdkPath: d.sandbox, environment: {'PATH': ''});

      check(sdk.d8Executable).equals(p.normalize(d8File.absolute.path));
    });

    test('auto-probes d8 at <sdkPath>/out/ReleaseX64/d8', () async {
      await _createMockSdkInSandbox();
      final exeName = Platform.isWindows ? 'd8.exe' : 'd8';
      await d.dir('out/ReleaseX64', [d.file(exeName, '')]).create();
      final d8File = File(d.path('out/ReleaseX64/$exeName'));

      final sdk = DartSdk(customSdkPath: d.sandbox, environment: {'PATH': ''});

      check(sdk.d8Executable).equals(p.normalize(d8File.absolute.path));
    });
  });

  group('DartSdk Equality & HashCode', () {
    test(
      'instances with identical configuration are equal and share hashCode',
      () {
        const sdk1 = DartSdk();
        const sdk2 = DartSdk();
        check(sdk1 == sdk2).isTrue;
        check(sdk1.hashCode).equals(sdk2.hashCode);

        const custom1 = DartSdk(
          customSdkPath: '/sdk',
          customD8Path: '/d8',
          customNodePath: '/node',
          environment: {'KEY': 'val'},
        );
        const custom2 = DartSdk(
          customSdkPath: '/sdk',
          customD8Path: '/d8',
          customNodePath: '/node',
          environment: {'KEY': 'val'},
        );
        check(custom1 == custom2).isTrue;
        check(custom1.hashCode).equals(custom2.hashCode);
      },
    );

    test('instances with different properties are not equal', () {
      const base = DartSdk();
      check(base == base.copyWith(customSdkPath: '/other')).isFalse;
      check(base == base.copyWith(customD8Path: '/other_d8')).isFalse;
      check(base == base.copyWith(customNodePath: '/other_node')).isFalse;
      check(base == base.copyWith(environment: {'A': '1'})).isFalse;

      const env1 = DartSdk(environment: {'A': '1', 'B': '2'});
      const env2 = DartSdk(environment: {'A': '1', 'B': '3'});
      check(env1 == env2).isFalse;
    });
  });

  group('DartSdk JS/Wasm Engine Resolution & Version Probing', () {
    test('resolveJsEngine honors node/d8 precedence consistently', () async {
      const noneSdk = DartSdk(environment: {'PATH': ''});
      check(noneSdk.resolveJsEngine()).isNull;

      await d.dir('bin', [d.file('node', ''), d.file('d8', '')]).create();
      final pathNode = p.normalize(File(d.path('bin/node')).absolute.path);
      final pathD8 = p.normalize(File(d.path('bin/d8')).absolute.path);

      final ambientSdk = DartSdk(environment: {'PATH': d.path('bin')});
      final ambientEngine = ambientSdk.resolveJsEngine();
      check(ambientEngine).isNotNull();
      check(ambientEngine!.kind).equals(JsEngineKind.node);
      check(ambientEngine.executable).equals(pathNode);

      final preferD8Sdk = DartSdk(
        customD8Path: pathD8,
        environment: {'PATH': d.path('bin')},
      );
      final d8Engine = preferD8Sdk.resolveJsEngine();
      check(d8Engine).isNotNull();
      check(d8Engine!.kind).equals(JsEngineKind.d8);
      check(d8Engine.executable).equals(pathD8);

      final bothCustomSdk = DartSdk(
        customD8Path: pathD8,
        customNodePath: pathNode,
        environment: {'PATH': ''},
      );
      final bothEngine = bothCustomSdk.resolveJsEngine();
      check(bothEngine).isNotNull();
      check(bothEngine!.kind).equals(JsEngineKind.node);
      check(bothEngine.executable).equals(pathNode);

      await d.dir('d8_only', [d.file('d8', '')]).create();
      final d8OnlySdk = DartSdk(environment: {'PATH': d.path('d8_only')});
      final fallbackEngine = d8OnlySdk.resolveJsEngine();
      check(fallbackEngine).isNotNull();
      check(fallbackEngine!.kind).equals(JsEngineKind.d8);
    });

    test('parseJsEngineVersion normalizes node and d8 output', () {
      check(DartSdk.parseJsEngineVersion(JsEngineKind.node, 'v24.23.0\n'))
          .equals('node v24.23.0');
      check(
        DartSdk.parseJsEngineVersion(
          JsEngineKind.node,
          '  v22.14.0-nightly.1  \n',
        ),
      ).equals('node v22.14.0-nightly.1');
      check(DartSdk.parseJsEngineVersion(JsEngineKind.node, 'node v20.0.0\n'))
          .equals('node v20.0.0');
      check(DartSdk.parseJsEngineVersion(JsEngineKind.node, '')).isNull;
      check(
        DartSdk.parseJsEngineVersion(
          JsEngineKind.node,
          '<<<BENCH_PRESS_JSON_START>>>\n',
        ),
      ).isNull;

      check(
        DartSdk.parseJsEngineVersion(JsEngineKind.d8, 'V8 version 15.7.111\n'),
      ).equals('d8 15.7.111');
      check(
        DartSdk.parseJsEngineVersion(
          JsEngineKind.d8,
          'V8 version 12.4.254.21 (candidate)\n',
        ),
      ).equals('d8 12.4.254.21 (candidate)');
      check(DartSdk.parseJsEngineVersion(JsEngineKind.d8, '15.7.111\n'))
          .equals('d8 15.7.111');
      check(DartSdk.parseJsEngineVersion(JsEngineKind.d8, 'd8 15.7.111\n'))
          .equals('d8 15.7.111');
      check(
        DartSdk.parseJsEngineVersion(JsEngineKind.d8, 'Usage: d8 [options]\n'),
      ).isNull;
    });

    test(
      'probeJsEngineVersion probes real node and fails soft on errors',
      () async {
        const sdk = DartSdk();
        final nodeExe = sdk.nodeExecutable;
        if (nodeExe != null) {
          final version = await DartSdk.probeJsEngineVersion(
            JsEngineKind.node,
            nodeExe,
          );
          check(version).isNotNull().startsWith('node v');
        }

        final missing = await DartSdk.probeJsEngineVersion(
          JsEngineKind.node,
          d.path('missing_node_binary'),
        );
        check(missing).isNull;

        if (!Platform.isWindows) {
          final mockD8 = File(d.path('mock_d8'))
            ..writeAsStringSync('''#!/bin/sh
if [ "\$1" = "--version" ]; then
  echo "V8 version 15.7.111"
  exit 0
fi
exit 2
''');
          Process.runSync('chmod', ['+x', mockD8.path]);
          final d8Version = await DartSdk.probeJsEngineVersion(
            JsEngineKind.d8,
            mockD8.path,
          );
          check(d8Version).equals('d8 15.7.111');

          final failing = File(d.path('fail_node'))
            ..writeAsStringSync('#!/bin/sh\necho "v24.0.0"\nexit 1\n');
          Process.runSync('chmod', ['+x', failing.path]);
          check(
            await DartSdk.probeJsEngineVersion(JsEngineKind.node, failing.path),
          ).isNull;

          final hanging = File(d.path('hang_node'))
            ..writeAsStringSync('#!/bin/sh\nexec sleep 10\n');
          Process.runSync('chmod', ['+x', hanging.path]);
          check(
            await DartSdk.probeJsEngineVersion(
              JsEngineKind.node,
              hanging.path,
              timeout: const Duration(milliseconds: 150),
            ),
          ).isNull;
        }
      },
    );
  });
}

Future<void> _createMockSdkInSandbox() async {
  // The executable must carry the name the platform actually looks for:
  // `DartSdk.dartExecutable` probes `dart.exe` on Windows, so a fixture that
  // only ever writes `bin/dart` makes a valid SDK look invalid there.
  await d.dir('bin', [
    d.file(Platform.isWindows ? 'dart.exe' : 'dart', ''),
  ]).create();
  await d.file('version', '3.14.0\n').create();
}
