import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zagents/di.dart';
import 'package:zagents/main.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/ui/screens/settings_appearance_screen.dart';
import 'package:zagents/ui/screens/settings_screen.dart';

import '../../test/support/test_doubles.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_language_test');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Widget wrap({AppSettings? settings}) => ProviderScope(
    overrides: testOverrides(
      dir: tempDir,
      settings: settings ?? AppSettings(apiKey: 'k'),
    ),
    child: const ZAgentsApp(),
  );

  testWidgets('default UI language is English', (WidgetTester tester) async {
    await tester.pumpWidget(wrap());
    await tester.pump();

    // Composer hint (home) and drawer title must be English on first run,
    // regardless of the test device locale.
    expect(find.text('Ask anything…'), findsOneWidget);
    expect(find.text('Tanya apa saja…'), findsNothing);
  });

  /// v1.72.0: Settings is a hub — the language radios live on the
  /// Appearance & Language category screen. Scrolls the hub tile into
  /// view, taps it and settles.
  Future<void> openAppearanceCategory(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-hub-appearance')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    await tester.tap(find.byKey(const Key('settings-hub-appearance')));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.byType(SettingsAppearanceScreen), findsOneWidget);
  }

  testWidgets('switching to Bahasa Indonesia updates home and settings', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(wrap());
    await tester.pump();

    // Open settings via the app bar button.
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.byType(SettingsScreen), findsOneWidget);

    // v1.72.0: the language section lives on the Appearance & Language
    // category screen. Its ListView is short, but the section header and
    // its radio tiles may not fit the viewport TOGETHER: scroll to the
    // header first, assert it, then scroll to the radios.
    await openAppearanceCategory(tester);
    await tester.dragUntilVisible(
      find.text('LANGUAGE'),
      find.byType(ListView),
      const Offset(0, -250),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(
      find.text('Appearance & Language'),
      findsOneWidget,
    ); // the category screen's AppBar
    expect(find.text('LANGUAGE'), findsOneWidget); // section titles uppercase

    await tester.dragUntilVisible(
      find.byKey(const Key('lang-id')),
      find.byType(ListView),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.text('English (default)'), findsOneWidget);

    // Switch to Indonesian via the radio tile.
    await tester.tap(find.byKey(const Key('lang-id')));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );

    // The category screen re-renders in Indonesian immediately — the
    // language controls stay on THIS screen.
    await tester.dragUntilVisible(
      find.text('BAHASA'),
      find.byType(ListView),
      const Offset(0, 250),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );

    expect(find.text('Tampilan & Bahasa'), findsOneWidget);
    expect(find.text('BAHASA'), findsOneWidget);
    expect(find.text('English (bawaan)'), findsOneWidget);
    expect(find.text('Settings'), findsNothing);

    // The choice is persisted in the settings controller.
    final BuildContext context = tester.element(
      find.byType(SettingsAppearanceScreen),
    );
    final ProviderContainer container = ProviderScope.containerOf(context);
    expect(container.read(settingsProvider).languageCode, 'id');

    // Back to the hub (now Indonesian), then home: the composer hint is
    // Indonesian too.
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.text('Pengaturan'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.text('Tanya apa saja…'), findsOneWidget);
    expect(find.text('Ask anything…'), findsNothing);
  });

  // v1.71.0 — the app-bar quick language menu is REMOVED (language
  // lives only in Settings). The old menu-based switch-back test is
  // replaced by a guard: the menu must NOT exist on the home app bar.
  testWidgets('app bar has no language quick menu (v1.71.0)', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        settings: AppSettings(apiKey: 'k', languageCode: 'id'),
      ),
    );
    await tester.pump();

    // Stored preference wins on startup: Indonesian.
    expect(find.text('Tanya apa saja…'), findsOneWidget);

    // The quick menu is gone; language switching is Settings-only.
    expect(find.byKey(const Key('language-menu')), findsNothing);
    expect(find.byIcon(Icons.language_rounded), findsNothing);
  });

  // v1.54.0 — Spanish is a first-class locale: a third radio row on
  // the Appearance & Language category screen (native name 'Español')
  // flips the whole UI to the es bundle.
  testWidgets('switching to Spanish updates settings and home', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(wrap());
    await tester.pump();

    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.byType(SettingsScreen), findsOneWidget);

    // v1.72.0: reveal the Appearance & Language category screen, then
    // the Spanish radio below its header.
    await openAppearanceCategory(tester);
    await tester.dragUntilVisible(
      find.text('LANGUAGE'),
      find.byType(ListView),
      const Offset(0, -250),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    await tester.dragUntilVisible(
      find.byKey(const Key('lang-es')),
      find.byType(ListView),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    // Native name, same convention as the Bahasa Indonesia row.
    expect(find.text('Español'), findsOneWidget);

    await tester.tap(find.byKey(const Key('lang-es')));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );

    // The header may have scrolled out of the lazy viewport (same as the
    // Bahasa flow above): bring it back before asserting. The language
    // controls stay on the category screen.
    await tester.dragUntilVisible(
      find.text('IDIOMA'),
      find.byType(ListView),
      const Offset(0, 250),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );

    // The category screen re-renders in Spanish immediately.
    expect(find.text('Apariencia e Idioma'), findsOneWidget);
    expect(find.text('IDIOMA'), findsOneWidget);

    // The choice is persisted in the settings controller.
    final BuildContext context = tester.element(
      find.byType(SettingsAppearanceScreen),
    );
    final ProviderContainer container = ProviderScope.containerOf(context);
    expect(container.read(settingsProvider).languageCode, 'es');

    // Back to the hub (now Spanish), then home: the composer hint is
    // Spanish too.
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.text('Ajustes'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    expect(find.text('Pregunta lo que sea…'), findsOneWidget);
    expect(find.text('Ask anything…'), findsNothing);
  });
}
