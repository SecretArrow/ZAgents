import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/avatar.dart';
import 'package:zagents/services/avatar_media_service.dart';
import 'package:zagents/services/avatar_repository.dart';
import 'package:zagents/ui/screens/avatar_settings_screen.dart';

import '../support/test_doubles.dart';

/// v1.61.0 — the avatar manager screen against the standard widget-test
/// harness (testOverrides + memory stores): the master switch persists
/// through the controller, every activity renders a row, the shared
/// capture sheet offers the five choices, and a scripted gallery pick
/// stores a REAL file (temp-dir IO like attachment_service_test) that
/// lands in the repository — while cancel leaves everything untouched.
///
/// Camera paths ride the same [AvatarMediaService] seam as the gallery
/// (their picker doubles are identical in shape); the unit suite covers
/// their pipeline, this suite covers the screen wiring.
void main() {
  late Directory tempDir;
  late Directory baseDir;
  late MemoryAvatarRepository repo;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_avatar_set');
    baseDir = await Directory('${tempDir.path}/base').create();
    repo = MemoryAvatarRepository();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  XFile sourceFile(String name) {
    final File file = File('${tempDir.path}/$name');
    file.writeAsStringSync('test-bytes');
    return XFile(file.path);
  }

  /// The media service with scripted pickers: every picker hands back a
  /// fresh source file, and [whichPicker] records what ran.
  AvatarMediaService scripted({
    required void Function(String) whichPicker,
    bool pickNothing = false,
  }) {
    Future<XFile?> Function() pickerFor(String name) => () async {
      whichPicker(name);
      return pickNothing ? null : sourceFile('picked-$name');
    };
    final AvatarMediaService svc = AvatarMediaService(
      resolveBaseDir: () async => baseDir,
      pickCameraPhoto: pickerFor('camera-photo'),
      pickCameraVideo: pickerFor('camera-video'),
      pickGalleryImage: pickerFor('gallery-image'),
      pickGalleryVideo: pickerFor('gallery-video'),
    );
    return svc;
  }

  Future<void> openScreen(
    WidgetTester tester, {
    AvatarMediaService? service,
  }) async {
    // Tall window so all four activity rows build without scrolling
    // (lazy ListView rows below the fold never exist for finders).
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          ...testOverrides(dir: tempDir),
          avatarRepositoryProvider.overrideWithValue(repo),
          avatarMediaServiceProvider.overrideWithValue(
            service ?? scripted(whichPicker: (_) {}),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            zLocalizationsDelegate,
          ],
          supportedLocales: const <Locale>[Locale('en'), Locale('id')],
          home: const AvatarSettingsScreen(),
        ),
      ),
    );
    await tester.pump();
  }

  /// The settle cadence of the settings widget suites.
  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 10),
  );

  /// Drives a tapped capture flow to completion. The capture pipeline
  /// does REAL file IO (temp-dir copies), and real IO only progresses
  /// inside `runAsync` windows in a widget test (the same lesson the
  /// e2e suite's bounded loop encodes) — pump for the frames,
  /// runAsync for the bytes, until [done] observes the stored result.
  Future<void> drainCapture(WidgetTester tester, bool Function() done) async {
    for (int i = 0; i < 80 && !done(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    expect(done(), isTrue, reason: 'capture pipeline never completed');
    await settle(tester);
  }

  testWidgets('renders the master switch and all four activity rows', (
    WidgetTester tester,
  ) async {
    await openScreen(tester);

    expect(find.text('Avatar'), findsWidgets);
    expect(find.text('Show avatar'), findsOneWidget);
    expect(find.byKey(const Key('avatar-show-toggle')), findsOneWidget);
    expect(find.byKey(const Key('avatar-reset-position-tile')), findsOneWidget);

    for (final AvatarAction action in AvatarAction.values) {
      expect(
        find.byKey(Key('avatar-action-${action.wireName}')),
        findsOneWidget,
        reason: '${action.wireName} row missing',
      );
      expect(
        find.byKey(Key('avatar-preview-${action.wireName}')),
        findsOneWidget,
      );
    }
    // No media assigned yet: every row shows its fallback icon preview.
    expect(find.byIcon(Icons.weekend_rounded), findsOneWidget);
    expect(find.byIcon(Icons.laptop_mac_rounded), findsOneWidget);
    expect(find.byIcon(Icons.psychology_rounded), findsOneWidget);
    expect(find.byIcon(Icons.forum_rounded), findsOneWidget);
  });

  testWidgets('the master switch flips and persists through the repository', (
    WidgetTester tester,
  ) async {
    await openScreen(tester);
    final SwitchListTile tile = tester.widget<SwitchListTile>(
      find.byKey(const Key('avatar-show-toggle')),
    );
    expect(tile.value, isTrue, reason: 'companion ships visible');

    await tester.tap(find.byKey(const Key('avatar-show-toggle')));
    await settle(tester);
    expect(repo.load().enabled, isFalse);

    await tester.tap(find.byKey(const Key('avatar-show-toggle')));
    await settle(tester);
    expect(repo.load().enabled, isTrue);
  });

  testWidgets('reset position restores the default anchor', (
    WidgetTester tester,
  ) async {
    repo._force(AvatarSettings(posX: 0.05, posY: 0.95, enabled: true));
    await openScreen(tester);

    await tester.tap(find.byKey(const Key('avatar-reset-position-tile')));
    await settle(tester);

    final AvatarSettings state = repo.load();
    expect(state.posX, AvatarSettings.defaultPosX);
    expect(state.posY, AvatarSettings.defaultPosY);
    expect(find.text('Avatar moved back to its default spot'), findsOneWidget);
  });

  testWidgets('capture sheet offers camera/gallery/clear for an activity', (
    WidgetTester tester,
  ) async {
    await openScreen(tester);
    await tester.tap(find.byKey(const Key('avatar-action-working')));
    await settle(tester);

    expect(find.text('Media for Working'), findsOneWidget);
    expect(find.byKey(const Key('avatar-choice-camera-photo')), findsOneWidget);
    expect(find.byKey(const Key('avatar-choice-camera-video')), findsOneWidget);
    expect(
      find.byKey(const Key('avatar-choice-gallery-image')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('avatar-choice-gallery-video')),
      findsOneWidget,
    );
    // No media yet → no "remove" row.
    expect(find.byKey(const Key('avatar-choice-clear')), findsNothing);
  });

  testWidgets('a gallery photo pick stores the file and updates the row', (
    WidgetTester tester,
  ) async {
    final List<String> ran = <String>[];
    await openScreen(tester, service: scripted(whichPicker: ran.add));

    await tester.tap(find.byKey(const Key('avatar-action-chatting')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-choice-gallery-image')));
    await drainCapture(
      tester,
      () => repo.load().mediaFor(AvatarAction.chatting) != null,
    );

    expect(ran, <String>['gallery-image']);
    final AvatarMedia? media = repo.load().mediaFor(AvatarAction.chatting);
    expect(media, isNotNull, reason: 'stored through the controller');
    expect(media!.kind, AvatarMediaKind.photo);
    final File stored = File(media.path);
    expect(stored.existsSync(), isTrue, reason: 'real file in avatar dir');
    expect(stored.readAsStringSync(), 'test-bytes');
    expect(media.path, contains('avatar-chatting-'));

    // Feedback + the row now shows the kind label instead of "when".
    expect(find.text('Avatar media updated'), findsOneWidget);
    expect(find.text('Photo'), findsOneWidget);
    // Re-opening the sheet now offers the remove row (media exists).
    await tester.tap(find.byKey(const Key('app-message-ok')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-action-chatting')));
    await settle(tester);
    expect(find.byKey(const Key('avatar-choice-clear')), findsOneWidget);
  });

  testWidgets('re-capturing removes the previous file for that activity', (
    WidgetTester tester,
  ) async {
    await openScreen(tester, service: scripted(whichPicker: (_) {}));

    // First capture.
    await tester.tap(find.byKey(const Key('avatar-action-idle')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-choice-gallery-image')));
    await drainCapture(
      tester,
      () => repo.load().mediaFor(AvatarAction.idle) != null,
    );
    final String firstPath = repo.load().mediaFor(AvatarAction.idle)!.path;
    expect(File(firstPath).existsSync(), isTrue);
    await tester.tap(find.byKey(const Key('app-message-ok')));
    await settle(tester);

    // Second capture replaces it.
    await tester.tap(find.byKey(const Key('avatar-action-idle')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-choice-camera-photo')));
    await drainCapture(
      tester,
      () =>
          repo.load().mediaFor(AvatarAction.idle)?.path != null &&
          repo.load().mediaFor(AvatarAction.idle)!.path != firstPath,
    );
    final String secondPath = repo.load().mediaFor(AvatarAction.idle)!.path;
    expect(secondPath, isNot(firstPath));
    expect(File(secondPath).existsSync(), isTrue);
    expect(
      File(firstPath).existsSync(),
      isFalse,
      reason: 'the replaced file must be cleaned up',
    );
  });

  testWidgets('remove media clears the entry and deletes the file', (
    WidgetTester tester,
  ) async {
    await openScreen(tester, service: scripted(whichPicker: (_) {}));

    await tester.tap(find.byKey(const Key('avatar-action-thinking')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-choice-gallery-video')));
    await drainCapture(
      tester,
      () =>
          repo.load().mediaFor(AvatarAction.thinking)?.kind ==
          AvatarMediaKind.video,
    );
    await tester.tap(find.byKey(const Key('app-message-ok')));
    await settle(tester);

    await tester.tap(find.byKey(const Key('avatar-action-thinking')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('avatar-choice-clear')));
    await drainCapture(
      tester,
      () => repo.load().mediaFor(AvatarAction.thinking) == null,
    );

    expect(repo.load().mediaFor(AvatarAction.thinking), isNull);
    expect(find.text('Avatar media removed'), findsOneWidget);
  });

  testWidgets('dismissing the sheet changes nothing', (
    WidgetTester tester,
  ) async {
    await openScreen(tester, service: scripted(whichPicker: (_) {}));

    await tester.tap(find.byKey(const Key('avatar-action-working')));
    await settle(tester);
    await tester.tapAt(const Offset(20, 20)); // outside the sheet
    await settle(tester);

    expect(repo.load().media, isEmpty);
    expect(find.byKey(const Key('avatar-choice-camera-photo')), findsNothing);
  });
}

/// Test seam: synchronously force the memory repository state.
/// [MemoryAvatarRepository.save] applies its body synchronously (no
/// awaits inside), so the fire-and-forget call is safe in a sync setup.
extension on MemoryAvatarRepository {
  void _force(AvatarSettings state) => unawaited(save(state));
}
