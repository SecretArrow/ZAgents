import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/services/opencode_native_runtime.dart';
import 'package:zagents/ui/widgets/native_runtime_banner.dart';

import '../support/test_doubles.dart';

/// v1.70.0 — the chat-anchored OpenCode Native progress banner: real
/// percentage + bar while the rootfs unpacks, indeterminate while it
/// boots, absent for every other engine and idle phase.
void main() {
  late Directory tempDir;
  late StreamController<OpenCodeNativeState> states;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('native-banner-');
    states = StreamController<OpenCodeNativeState>.broadcast();
  });

  tearDown(() async {
    await states.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  AppSettings defaultSettings() => AppSettings(
    apiKey: 'test-key',
    model: 'gpt-test',
  );

  AppSettings nativeSettings() => defaultSettings().copyWith(
    engine: LlmEngine.opencodeNative,
    providerName: 'OpenCode Native',
    baseUrl: 'http://127.0.0.1:4097',
  );

  Widget host(AppSettings settings) => ProviderScope(
    overrides: <Override>[
      ...testOverrides(dir: tempDir, settings: settings),
      opencodeNativeStateProvider.overrideWith((Ref ref) => states.stream),
    ],
    child: const MaterialApp(
      localizationsDelegates: <LocalizationsDelegate<dynamic>>[
        zLocalizationsDelegate,
        DefaultMaterialLocalizations.delegate,
      ],
      supportedLocales: <Locale>[Locale('en')],
      home: Scaffold(
        body: Column(children: <Widget>[NativeRuntimeBanner()]),
      ),
    ),
  );

  testWidgets('renders nothing while the runtime is idle', (tester) async {
    await tester.pumpWidget(host(nativeSettings()));
    // No event on the stream yet — the fallback snapshot is notInstalled.
    expect(find.byKey(const Key('native-runtime-banner')), findsNothing);
  });

  testWidgets('shows a determinate bar + percentage while extracting', (
    tester,
  ) async {
    await tester.pumpWidget(host(nativeSettings()));
    states.add(
      const OpenCodeNativeState(
        phase: OpenCodeNativePhase.installing,
        progress: 0.42,
        message: 'extracting bundled rootfs',
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('native-runtime-banner')), findsOneWidget);
    expect(find.byKey(const Key('native-runtime-banner-bar')), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('shows an indeterminate spinner while booting', (tester) async {
    await tester.pumpWidget(host(nativeSettings()));
    states.add(
      const OpenCodeNativeState(
        phase: OpenCodeNativePhase.starting,
        message: 'waiting for serve',
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('native-runtime-banner')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byKey(const Key('native-runtime-banner-percent')), findsNothing);
  });

  testWidgets('stays hidden for non-native engines even while busy', (
    tester,
  ) async {
    await tester.pumpWidget(host(defaultSettings()));
    states.add(
      const OpenCodeNativeState(
        phase: OpenCodeNativePhase.installing,
        progress: 0.5,
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('native-runtime-banner')), findsNothing);
  });
}
