import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/ui/screens/voice_settings_screen.dart';

import '../support/test_doubles.dart';

/// v1.58.0 — the Voice settings screen against a DEAD TTS engine.
///
/// The 'flutter_tts' method channel is mocked to answer null for every
/// call (what a missing engine looks like from Dart): the screen's probe
/// must degrade to the offline labels and a disabled Test-voice button,
/// never to a platform error. No test depends on a live engine. The
/// harness mirrors the settings widget-test conventions (testOverrides +
/// the memory settings repository) with the screen pumped directly — the
/// Settings tile wiring belongs to the orchestrator, not to this suite.
void main() {
  late Directory tempDir;
  const MethodChannel ttsChannel = MethodChannel('flutter_tts');

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_voice_set');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ttsChannel, (MethodCall call) async => null);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ttsChannel, null);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// The settle cadence used across this file (settings_test.dart's).
  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 15),
  );

  /// Pumps the screen hosted like module_setup_sheet_test's _host:
  /// testOverrides + the app's localization delegate, home =
  /// [VoiceSettingsScreen]. Two extra pumps: the first renders the
  /// probe's loading state, the second drains the dead-engine mock
  /// answers and rebuilds the offline state (a plain pumpAndSettle
  /// alone would hang on the transient probe spinner).
  Future<ProviderContainer> openScreen(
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
            return MaterialApp(
              locale: const Locale('en'),
              localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
                zLocalizationsDelegate,
              ],
              supportedLocales: const <Locale>[Locale('en'), Locale('id')],
              home: const VoiceSettingsScreen(),
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return container;
  }

  testWidgets('renders the v1.58.0 defaults (auto, Automatic, 0.5, off)', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(tester);

    expect(find.text('Voice settings'), findsOneWidget);
    expect(container.read(settingsProvider).voiceResponseLanguage, 'auto');
    expect(container.read(settingsProvider).voiceAutoDetect, isTrue);
    expect(container.read(settingsProvider).voiceSpeechRate, 0.5);
    expect(container.read(settingsProvider).voiceTranslationMode, 'off');

    // Auto-detect: ON by default with label + hint lines rendered.
    expect(find.text('Auto-detect language'), findsOneWidget);
    final SwitchListTile autoDetect = tester.widget<SwitchListTile>(
      find.byKey(const Key('voice-autodetect-toggle')),
    );
    expect(autoDetect.value, isTrue);

    // Response language: the Automatic label is the tile value.
    final Text responseValue = tester.widget<Text>(
      find.byKey(const Key('voice-response-language-value')),
    );
    expect(responseValue.data, 'Auto — match the spoken language');

    // TTS voice: the default label (a dead engine resolves no name).
    expect(find.text('Default voice'), findsOneWidget);

    // Rate: the 0.5 default on the 0.1..2.0 grid.
    final Slider rate = tester.widget<Slider>(
      find.byKey(const Key('voice-rate-slider')),
    );
    expect(rate.value, 0.5);
    expect(rate.min, 0.1);
    expect(rate.max, 2.0);

    // Translation: 'off' selected on the segmented row.
    expect(find.text('Live translation'), findsOneWidget);
    final SegmentedButton<String> mode = tester.widget<SegmentedButton<String>>(
      find.byKey(const Key('voice-translation-mode')),
    );
    expect(mode.selected, contains('off'));

    // v1.59.0 — AI-assisted processing: ON by default. The toggle is
    // the LAST card, BELOW everything asserted above — scrolling to it
    // LAST keeps every v1.58.0 layout expectation intact (scrolling
    // earlier would evict the top cards from the tree).
    expect(container.read(settingsProvider).voiceAiProcessing, isTrue);
    await tester.scrollUntilVisible(
      find.byKey(const Key('voice-ai-processing-toggle')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    expect(find.text('Refine speech with AI'), findsOneWidget);
    final SwitchListTile aiProcessing = tester.widget<SwitchListTile>(
      find.byKey(const Key('voice-ai-processing-toggle')),
    );
    expect(aiProcessing.value, isTrue);
  });

  testWidgets('toggling auto-detect off persists voiceAutoDetect=false', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(tester);

    await tester.tap(find.byKey(const Key('voice-autodetect-toggle')));
    await settle(tester);

    // The switch rides settingsProvider.update — the memory settings
    // repository of the harness keeps the last write.
    expect(container.read(settingsProvider).voiceAutoDetect, isFalse);
    final SwitchListTile after = tester.widget<SwitchListTile>(
      find.byKey(const Key('voice-autodetect-toggle')),
    );
    expect(after.value, isFalse);
  });

  testWidgets(
    'toggling AI processing off persists voiceAiProcessing=false (raw local)',
    (WidgetTester tester) async {
      final ProviderContainer container = await openScreen(tester);

      // The toggle is the LAST card — scroll it into view before tapping.
      await tester.scrollUntilVisible(
        find.byKey(const Key('voice-ai-processing-toggle')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('voice-ai-processing-toggle')));
      await settle(tester);

      expect(container.read(settingsProvider).voiceAiProcessing, isFalse);
      final SwitchListTile after = tester.widget<SwitchListTile>(
        find.byKey(const Key('voice-ai-processing-toggle')),
      );
      expect(after.value, isFalse);
    },
  );

  testWidgets('silence threshold slider renders the 2s default and persists '
      'a drag (v1.66.0)', (WidgetTester tester) async {
    final ProviderContainer container = await openScreen(tester);

    // Second-to-last card: scroll it into view like the AI toggle above.
    expect(container.read(settingsProvider).voiceSilenceSeconds, 2.0);
    await tester.scrollUntilVisible(
      find.byKey(const Key('voice-silence-slider')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);

    // The 2s default on the 1.0..10.0 half-second grid, labeled in the
    // app language (the harness pumps 'en').
    expect(find.text('Silence threshold'), findsOneWidget);
    final Slider silence = tester.widget<Slider>(
      find.byKey(const Key('voice-silence-slider')),
    );
    expect(silence.value, 2.0);
    expect(silence.min, 1.0);
    expect(silence.max, 10.0);
    expect(silence.divisions, 18);
    expect(find.byKey(const Key('voice-silence-value')), findsOneWidget);
    // The value line under the slider (the Slider.label itself only
    // exists mid-drag, so the settled tree carries exactly one).
    expect(find.text('2.0 seconds'), findsOneWidget);

    // A tap on the track center moves the value to the midpoint (5.5,
    // on the 0.5 s grid) and persists it through the settings store.
    await tester.tap(find.byKey(const Key('voice-silence-slider')));
    await settle(tester);

    expect(container.read(settingsProvider).voiceSilenceSeconds, 5.5);
    final Slider moved = tester.widget<Slider>(
      find.byKey(const Key('voice-silence-slider')),
    );
    expect(moved.value, 5.5);
    expect(find.text('5.5 seconds'), findsOneWidget);
  });

  testWidgets('language sheet lists registry rows and persists the code', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(tester);

    await tester.tap(find.byKey(const Key('voice-response-language-tile')));
    await settle(tester);

    expect(find.byKey(const Key('voice-language-sheet')), findsOneWidget);
    expect(find.byKey(const Key('voice-language-auto')), findsOneWidget);
    expect(find.byKey(const Key('voice-language-id')), findsOneWidget);
    expect(find.byKey(const Key('voice-language-en')), findsOneWidget);
    // Registry rows show the native name with the English subtitle.
    expect(find.text('Bahasa Indonesia'), findsOneWidget);
    expect(find.text('Indonesian'), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-language-id')));
    await settle(tester);

    expect(container.read(settingsProvider).voiceResponseLanguage, 'id');

    // Reopening shows the picked language's native name on the tile.
    await tester.tap(find.byKey(const Key('voice-response-language-tile')));
    await settle(tester);
    expect(find.byKey(const Key('voice-language-sheet')), findsOneWidget);
    final Text responseValue = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const Key('voice-response-language-tile')),
        matching: find.byKey(const Key('voice-response-language-value')),
      ),
    );
    expect(responseValue.data, 'Bahasa Indonesia');
  });

  testWidgets("'Automatic' resets a seeded non-auto response language", (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(
      tester,
      settings: AppSettings(voiceResponseLanguage: 'id'),
    );

    // The seeded non-auto state shows the language's native name.
    final Text seeded = tester.widget<Text>(
      find.byKey(const Key('voice-response-language-value')),
    );
    expect(seeded.data, 'Bahasa Indonesia');

    await tester.tap(find.byKey(const Key('voice-response-language-tile')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('voice-language-auto')));
    await settle(tester);

    expect(container.read(settingsProvider).voiceResponseLanguage, 'auto');
    final Text after = tester.widget<Text>(
      find.byKey(const Key('voice-response-language-value')),
    );
    expect(after.data, 'Auto — match the spoken language');
  });

  testWidgets('translation mode switch persists "continuous"', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(tester);

    // The segmented row sits near the fold of the lazy ListView.
    await tester.scrollUntilVisible(
      find.text('Continuous'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);
    await tester.tap(find.text('Continuous'));
    await settle(tester);

    expect(container.read(settingsProvider).voiceTranslationMode, 'continuous');
    final SegmentedButton<String> mode = tester.widget<SegmentedButton<String>>(
      find.byKey(const Key('voice-translation-mode')),
    );
    expect(mode.selected, contains('continuous'));
  });

  testWidgets('rate slider drag persists the changed double', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await openScreen(tester);

    final Slider before = tester.widget<Slider>(
      find.byKey(const Key('voice-rate-slider')),
    );
    expect(before.value, 0.5);

    // A rightward drag saturates the track: the thumb ends at max and
    // the persisted double snaps onto the one-decimal grid.
    await tester.drag(
      find.byKey(const Key('voice-rate-slider')),
      const Offset(400, 0),
    );
    await settle(tester);

    expect(container.read(settingsProvider).voiceSpeechRate, 2.0);
    final Slider after = tester.widget<Slider>(
      find.byKey(const Key('voice-rate-slider')),
    );
    expect(after.value, 2.0);
  });

  testWidgets('dead engine: test button disabled + offline label shown', (
    WidgetTester tester,
  ) async {
    await openScreen(tester);

    // The Test-voice card sits below the fold of the lazy ListView.
    await tester.scrollUntilVisible(
      find.byKey(const Key('voice-test-voice-btn')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await settle(tester);

    // The dead engine probe resolved offline: the button is disabled
    // and the no-engine note replaces the loading spinner.
    final FilledButton button = tester.widget<FilledButton>(
      find.byKey(const Key('voice-test-voice-btn')),
    );
    expect(button.onPressed, isNull);
    expect(find.byKey(const Key('voice-no-tts-engine')), findsOneWidget);
    expect(
      find.text('No text-to-speech engine is installed on this device'),
      findsOneWidget,
    );
  });
}
