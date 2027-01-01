import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_native_client.dart';
import 'package:zagents/services/opencode_native_runtime.dart';

/// v1.70.0 — the zero-setup guarantees of the OpenCode Native transport:
/// an empty model on a fresh preset is resolved automatically, and the
/// extraction progress math stays in an honest window.
void main() {
  group('OpenCodeNativeClient zero-setup model resolver', () {
    late Directory tempRoot;
    late Directory installDir;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('ocn-zero-setup-');
      final Directory prootDir = Directory('${tempRoot.path}/nativelib')
        ..createSync(recursive: true);
      File('${prootDir.path}/libproot.so').writeAsStringSync('ELF');
      installDir = Directory('${tempRoot.path}/opencode-native')
        ..createSync(recursive: true);
      // Installed + password present: ensureReady() boots straight to
      // running without touching the network.
      File('${installDir.path}/installed.marker').writeAsStringSync('x');
      File('${installDir.path}/password').writeAsStringSync('pw123');
    });

    tearDown(() {
      if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
    });

    OpenCodeNativeRuntime runningRuntime() => OpenCodeNativeRuntime(
      readNativeInfo: () async =>
          OpenCodeNativeInfo(nativeLibraryDir: '${tempRoot.path}/nativelib'),
      launchProcess:
          (String exe, List<String> args, Map<String, String> env) async =>
              NativeProcessHandle(
                exitCode: Completer<int>().future,
                kill: () async => true,
              ),
      probeServer: (Uri base, String pw) async => true,
      installDirFactory: () async => installDir,
      probeTimeout: const Duration(milliseconds: 200),
      probeInterval: const Duration(milliseconds: 10),
    );

    test(
      'an empty model triggers the resolver and is used for the request',
      () async {
        final OpenCodeNativeRuntime runtime = runningRuntime();
        addTearDown(runtime.dispose);
        bool resolverCalled = false;
        final OpenCodeNativeClient client = OpenCodeNativeClient(
          runtime: runtime,
          modelResolver: () async {
            resolverCalled = true;
            return 'opencode/auto-picked-model';
          },
        );

        // The inner transport has no server in this test — the request
        // itself fails, but the RESOLVER path is what this test observes.
        try {
          await client.complete(
            config: const LlmConfig(
              baseUrl: 'http://127.0.0.1:4097',
              apiKey: '',
              model: '',
            ),
            messages: const <Map<String, dynamic>>[
              <String, dynamic>{'role': 'user', 'content': 'hello'},
            ],
          );
        } catch (_) {
          // expected: no opencode server in the test zone
        }
        expect(resolverCalled, isTrue);
      },
    );

    test('a preset model never consults the resolver', () async {
      final OpenCodeNativeRuntime runtime = runningRuntime();
      addTearDown(runtime.dispose);
      bool resolverCalled = false;
      final OpenCodeNativeClient client = OpenCodeNativeClient(
        runtime: runtime,
        modelResolver: () async {
          resolverCalled = true;
          return 'should-not-be-used';
        },
      );

      try {
        await client.complete(
          config: const LlmConfig(
            baseUrl: 'http://127.0.0.1:4097',
            apiKey: '',
            model: 'user/picked-model',
          ),
          messages: const <Map<String, dynamic>>[
            <String, dynamic>{'role': 'user', 'content': 'hello'},
          ],
        );
      } catch (_) {
        // expected: no opencode server in the test zone
      }
      expect(resolverCalled, isFalse);
    });
  });

  group('OpenCodeNativeRuntime.progressFor', () {
    test('maps extracted bytes onto the 2.85x expected window', () {
      const int bundle = 258 * 1024 * 1024; // ~the real 258 MB bundle
      final int expected = (bundle * 2.85).round();
      expect(
        OpenCodeNativeRuntime.progressFor(
          extractedBytes: expected ~/ 2,
          bundleBytes: bundle,
        ),
        closeTo(0.5, 0.01),
      );
    });

    test('clamps into the honest 2-98% window at both ends', () {
      const int bundle = 258 * 1024 * 1024;
      expect(
        OpenCodeNativeRuntime.progressFor(
          extractedBytes: 0,
          bundleBytes: bundle,
        ),
        0.02,
      );
      expect(
        OpenCodeNativeRuntime.progressFor(
          extractedBytes: 1024 * 1024 * 1024 * 10,
          bundleBytes: bundle,
        ),
        0.98,
      );
    });
  });
}
