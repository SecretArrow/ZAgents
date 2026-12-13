import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/avatar.dart';
import 'package:zagents/services/avatar_repository.dart';
import 'package:zagents/services/settings_repository.dart';
import 'package:zagents/ui/widgets/avatar_companion.dart';

/// v1.61.0 — the floating bubble's own behaviour, pumped as the raw
/// [AvatarBubble] exactly like the module repair card tests: fallback
/// icon + status pill, press-hold-move drag with clamping, one persist
/// per drag release (never per move), the pencil badge and tap-menu
/// callbacks, and the provider wiring that hides the companion when the
/// master switch is off. Video/photo media rendering stays
/// out-of-scope here on purpose — the looping player needs a real
/// platform texture and the image decode never completes inside the
/// async widget-test zone (the same trade-off voice_settings_screen_test
/// documents for TTS probes).
void main() {
  const MethodChannel haptics = MethodChannel(
    'flutter/platform',
    JSONMethodCodec(),
  );

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(haptics, (MethodCall call) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(haptics, null);
  });

  /// The bubble fills a fixed 400x600 stage so drag deltas map onto
  /// predictable fractions. Align anchors the bubble box (88 wide —
  /// the circle's width, the pill is pinned to it) inside the parent's
  /// slack, so the CIRCLE's center sits at (400 - 88) * f + 44.
  double centerX(double fraction) => (400 - 88) * fraction + 44;

  Future<void> pumpBubble(
    WidgetTester tester, {
    AvatarAction action = AvatarAction.idle,
    AvatarMedia? media,
    double posX = AvatarSettings.defaultPosX,
    double posY = AvatarSettings.defaultPosY,
    void Function(double, double)? onPositionChanged,
    VoidCallback? onOpenPicker,
    VoidCallback? onOpenMenu,
  }) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
          zLocalizationsDelegate,
        ],
        supportedLocales: const <Locale>[Locale('en'), Locale('id')],
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: AvatarBubble(
              action: action,
              media: media,
              posX: posX,
              posY: posY,
              onPositionChanged: onPositionChanged,
              onOpenPicker: onOpenPicker,
              onOpenMenu: onOpenMenu,
            ),
          ),
        ),
      ),
    );
  }

  Offset bubbleCenter(WidgetTester tester) =>
      tester.getCenter(find.byKey(const Key('avatar-circle')));

  testWidgets('renders the themed fallback icon + status pill per activity', (
    WidgetTester tester,
  ) async {
    await pumpBubble(tester, action: AvatarAction.working);
    expect(find.byKey(const Key('avatar-fallback-icon')), findsOneWidget);
    expect(find.byKey(const Key('avatar-media-image')), findsNothing);
    expect(find.text('is working'), findsOneWidget);
    expect(find.byIcon(Icons.laptop_mac_rounded), findsOneWidget);

    // Idle keeps its own icon and label.
    await pumpBubble(tester, action: AvatarAction.idle);
    expect(find.text('is chilling'), findsOneWidget);
    expect(find.byIcon(Icons.weekend_rounded), findsOneWidget);

    // The pencil badge rides the circle's bottom-right (reference card).
    expect(find.byKey(const Key('avatar-pencil-badge')), findsOneWidget);
  });

  testWidgets(
    'a press-hold-move drag moves the bubble and persists ONCE on release',
    (WidgetTester tester) async {
      final List<(double, double)> persisted = <(double, double)>[];
      await pumpBubble(
        tester,
        onPositionChanged: (double x, double y) => persisted.add((x, y)),
      );
      final Offset start = bubbleCenter(tester);
      expect(start.dx, closeTo(centerX(AvatarSettings.defaultPosX), 0.5));

      final TestGesture gesture = await tester.startGesture(start);
      await tester.pump();
      await gesture.moveBy(const Offset(-100, 120));
      await tester.pump();
      await gesture.moveBy(const Offset(-50, 30));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      // Finger-true tracking: the bubble moved by the FULL drag distance
      // (-150, +150) — the fraction math divides by the parent's slack
      // (parent minus bubble box), never by the parent, so the bubble
      // never trails the finger.
      final Offset end = bubbleCenter(tester);
      expect(end.dx, closeTo(start.dx - 150, 1));
      expect(end.dy, closeTo(start.dy + 150, 1));
      // ONE persist for the whole drag — never a save storm per move.
      expect(persisted.length, 1);
      expect(
        persisted.single.$1,
        closeTo(AvatarSettings.defaultPosX - 150 / (400 - 88), 0.01),
        reason: 'horizontal fraction advanced by delta over the slack',
      );
      expect(
        persisted.single.$2,
        allOf(greaterThan(AvatarSettings.defaultPosY), lessThanOrEqualTo(1)),
        reason: 'moved down and clamped inside the screen',
      );
    },
  );

  testWidgets('a drag never leaves the screen: fractions clamp at the edges', (
    WidgetTester tester,
  ) async {
    final List<(double, double)> persisted = <(double, double)>[];
    await pumpBubble(
      tester,
      posX: 0.9,
      posY: 0.05,
      onPositionChanged: (double x, double y) => persisted.add((x, y)),
    );
    final Offset start = bubbleCenter(tester);

    final TestGesture gesture = await tester.startGesture(start);
    await tester.pump();
    await gesture.moveBy(const Offset(600, -600));
    await tester.pump();
    await gesture.up();
    await tester.pump();

    final Offset end = bubbleCenter(tester);
    expect(end.dx, lessThanOrEqualTo(400 + 0.5));
    expect(end.dy, greaterThanOrEqualTo(-0.5));
    expect(persisted.single.$1, 1, reason: 'clamped fraction, not offscreen');
    expect(persisted.single.$2, 0);
  });

  testWidgets(
    'an external position update (reset tile) is adopted while idle',
    (WidgetTester tester) async {
      await pumpBubble(tester, posX: 0.2, posY: 0.2);
      expect(bubbleCenter(tester).dx, closeTo(centerX(0.2), 0.5));

      // Same widget, new fractions from the controller after a reset.
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            zLocalizationsDelegate,
          ],
          supportedLocales: const <Locale>[Locale('en'), Locale('id')],
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 600,
              child: AvatarBubble(
                action: AvatarAction.idle,
                posX: AvatarSettings.defaultPosX,
                posY: AvatarSettings.defaultPosY,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        bubbleCenter(tester).dx,
        closeTo(centerX(AvatarSettings.defaultPosX), 0.5),
        reason: 'reset fractions re-anchor the bubble',
      );
    },
  );

  testWidgets(
    'tap on the circle opens the quick menu callback; pencil opens the picker',
    (WidgetTester tester) async {
      int menuTaps = 0;
      int pickerTaps = 0;
      await pumpBubble(
        tester,
        onOpenMenu: () => menuTaps++,
        onOpenPicker: () => pickerTaps++,
      );
      await tester.tap(find.byKey(const Key('avatar-circle')));
      await tester.pump();
      expect(menuTaps, 1);
      expect(pickerTaps, 0);

      await tester.tap(find.byKey(const Key('avatar-pencil-badge')));
      await tester.pump();
      expect(pickerTaps, 1, reason: 'the badge targets the CURRENT activity');
      expect(menuTaps, 1);
    },
  );

  /// Minimal scope for the companion's provider wiring: the chat and
  /// voice controllers build trivially (their providers' build() bodies
  /// only read repositories the companion never drives), so the full
  /// testOverrides harness is unnecessary — and it would DUPLICATE the
  /// avatarRepositoryProvider override, which riverpod rejects.
  Widget companionScope(AvatarRepository repo, {Widget? child}) =>
      ProviderScope(
        overrides: <Override>[
          settingsRepositoryProvider.overrideWithValue(
            MemorySettingsRepository(),
          ),
          avatarRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            zLocalizationsDelegate,
          ],
          supportedLocales: const <Locale>[Locale('en'), Locale('id')],
          home: Scaffold(body: child ?? const AvatarCompanion()),
        ),
      );

  testWidgets('the companion is a no-op while the master switch is off', (
    WidgetTester tester,
  ) async {
    final MemoryAvatarRepository repo = MemoryAvatarRepository(
      const AvatarSettings(enabled: false),
    );
    await tester.pumpWidget(companionScope(repo));
    await tester.pump();
    expect(find.byKey(const Key('avatar-companion')), findsNothing);
    expect(repo.load().enabled, isFalse);
  });

  testWidgets(
    'the live companion shows the idle bubble when nothing is running',
    (WidgetTester tester) async {
      final MemoryAvatarRepository repo = MemoryAvatarRepository();
      await tester.pumpWidget(companionScope(repo));
      await tester.pump();
      expect(find.byKey(const Key('avatar-companion')), findsOneWidget);
      // No chat run, no voice call → the relaxed default with its pill.
      expect(find.byKey(const Key('avatar-fallback-icon')), findsOneWidget);
      expect(find.text('is chilling'), findsOneWidget);
      expect(find.byIcon(Icons.weekend_rounded), findsOneWidget);
    },
  );
}
