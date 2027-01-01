import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zagents/di.dart';
import 'package:zagents/main.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/ui/screens/settings_screen.dart';

import '../../test/support/test_doubles.dart';

/// v1.57.0 — Settings wiring for the OpenCode Serve EXECUTION mode.
///
/// The execution toggle and the tasks-manager tile are gated on the
/// ACTIVE provider engine (settings.engine == LlmEngine.opencodeServe):
/// only OpenCode Serve users ever see them, because no other engine
/// runs the execution path. The harness mirrors settings_test.dart's
/// openSettings, parameterized on the settings under test.

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_oc_toggle');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  /// The settle cadence used across this file (same constants as
  /// settings_test.dart).
  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 15),
  );

  /// settings_test.dart's openSettings, parameterized on [settings]:
  /// boots the app with testOverrides, opens the Settings tab and
  /// hands back the provider container.
  Future<ProviderContainer> openSettings(
    WidgetTester tester, {
    AppSettings? settings,
  }) async {
    late ProviderContainer container;
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          ...testOverrides(dir: tempDir, settings: settings),
        ],
        child: Builder(
          builder: (BuildContext context) {
            container = ProviderScope.containerOf(context);
            return const ZAgentsApp();
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await settle(tester);
    expect(find.byType(SettingsScreen), findsOneWidget);
    return container;
  }

  /// v1.72.0: Settings is a hub — the execution controls live on the
  /// AI Behavior category screen. Scrolls the hub tile into view, taps
  /// it and settles.
  Future<void> openAiCategory(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-hub-ai')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    await tester.tap(find.byKey(const Key('settings-hub-ai')));
    await settle(tester);
  }

  testWidgets('OpenCode Serve engine shows the toggle and tasks tile', (
    WidgetTester tester,
  ) async {
    await openSettings(
      tester,
      settings: AppSettings(engine: LlmEngine.opencodeServe),
    );
    await openAiCategory(tester);

    // The execution section sits below the agent + auto-retry cards;
    // reveal it in the lazy AI screen list before asserting.
    await tester.scrollUntilVisible(
      find.byKey(const Key('opencode-execution-toggle')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    expect(find.byKey(const Key('opencode-execution-toggle')), findsOneWidget);
    expect(find.byKey(const Key('opencode-tasks-tile')), findsOneWidget);
  });

  testWidgets('other engines never show the execution controls', (
    WidgetTester tester,
  ) async {
    await openSettings(tester, settings: AppSettings(engine: LlmEngine.openai));
    // v1.72.0: the controls live on the AI Behavior screen — open the
    // category first, THEN assert the gate never built them.
    await openAiCategory(tester);

    // The whole section is gated on the engine: neither control is
    // ever built (skipOffstage false also covers never-built lazy
    // items — plain finders cannot see them).
    expect(
      find.byKey(const Key('opencode-execution-toggle'), skipOffstage: false),
      findsNothing,
    );
    expect(
      find.byKey(const Key('opencode-tasks-tile'), skipOffstage: false),
      findsNothing,
    );
  });

  testWidgets('tapping the execution toggle persists the switch', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openSettings(
      tester,
      settings: AppSettings(engine: LlmEngine.opencodeServe),
    );
    // The execution mode ships OFF.
    expect(container.read(settingsProvider).opencodeExecutionMode, isFalse);

    await openAiCategory(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('opencode-execution-toggle')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    await tester.tap(find.byKey(const Key('opencode-execution-toggle')));
    await settle(tester);

    // The toggle rides settingsProvider.update — the memory settings
    // repository of the harness keeps the last write, same
    // persistence pattern as settings_test.dart's switch tests.
    expect(container.read(settingsProvider).opencodeExecutionMode, isTrue);
  });
}
