import 'dart:async' show unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/di.dart';
import 'package:zagents/models/avatar.dart';
import 'package:zagents/services/avatar_repository.dart';

/// v1.61.0 — the avatar store: model JSON contract, prefs repository
/// roundtrip/corruption paths, and the controller's immediate-persist
/// semantics. Mirrors settings_repository_test / cron_repository_test
/// conventions (mock prefs, memory repo doubles).
void main() {
  group('AvatarAction', () {
    test('wire names round-trip and unknown names drop', () {
      for (final AvatarAction action in AvatarAction.values) {
        expect(AvatarAction.fromWireName(action.wireName), action);
      }
      expect(AvatarAction.fromWireName('santai'), isNull);
      expect(AvatarAction.fromWireName(null), isNull);
    });

    test('kind wire names round-trip and unknown kinds drop', () {
      for (final AvatarMediaKind kind in AvatarMediaKind.values) {
        expect(AvatarMediaKind.fromWireName(kind.wireName), kind);
      }
      expect(AvatarMediaKind.fromWireName('sticker'), isNull);
    });
  });

  group('deriveAvatarAction', () {
    test('nothing going on → idle (santai)', () {
      expect(deriveAvatarAction(), AvatarAction.idle);
    });

    test('a busy chat turn → working', () {
      expect(deriveAvatarAction(chatRunning: true), AvatarAction.working);
    });

    test('a live voice call → chatting (connecting/listening/speaking)', () {
      expect(deriveAvatarAction(voiceCallActive: true), AvatarAction.chatting);
    });

    test('the call thinking phase wins over everything', () {
      expect(
        deriveAvatarAction(
          chatRunning: true,
          voiceCallActive: true,
          voiceThinking: true,
        ),
        AvatarAction.thinking,
      );
    });

    test(
      'a live call beats a running agent task (call is the dominant mode)',
      () {
        expect(
          deriveAvatarAction(chatRunning: true, voiceCallActive: true),
          AvatarAction.chatting,
        );
      },
    );
  });

  group('AvatarSettings', () {
    test('defaults: visible, right-mid anchor, no media', () {
      final AvatarSettings s = AvatarSettings();
      expect(s.enabled, isTrue);
      expect(s.posX, AvatarSettings.defaultPosX);
      expect(s.posY, AvatarSettings.defaultPosY);
      expect(s.media, isEmpty);
      expect(s.mediaFor(AvatarAction.working), isNull);
    });

    test('JSON round-trips switch, position and every action media kind', () {
      final AvatarSettings original = AvatarSettings(
        enabled: false,
        posX: 0.1,
        posY: 0.9,
        media: <AvatarAction, AvatarMedia>{
          AvatarAction.idle: const AvatarMedia(
            kind: AvatarMediaKind.animation,
            path: '/doc/avatar/avatar-idle-x.gif',
          ),
          AvatarAction.working: const AvatarMedia(
            kind: AvatarMediaKind.photo,
            path: '/doc/avatar/avatar-working-x.jpg',
          ),
          AvatarAction.thinking: const AvatarMedia(
            kind: AvatarMediaKind.video,
            path: '/doc/avatar/avatar-thinking-x.mp4',
          ),
          AvatarAction.chatting: const AvatarMedia(
            kind: AvatarMediaKind.photo,
            path: '/doc/avatar/avatar-chatting-x.png',
          ),
        },
      );
      final AvatarSettings restored = AvatarSettings.fromJson(
        original.toJson(),
      );
      expect(restored.enabled, isFalse);
      expect(restored.posX, 0.1);
      expect(restored.posY, 0.9);
      expect(restored.media, original.media);
    });

    test('unknown actions/kinds/empty paths are dropped on load', () {
      final AvatarSettings restored = AvatarSettings.fromJson(<String, dynamic>{
        'enabled': true,
        'media': <String, dynamic>{
          'santai': <String, dynamic>{'kind': 'photo', 'path': '/a.jpg'},
          'working': <String, dynamic>{'kind': 'sticker', 'path': '/b.stk'},
          'chatting': <String, dynamic>{'kind': 'photo', 'path': ''},
          'thinking': 'not-a-map',
        },
      });
      expect(restored.media, isEmpty);
    });

    test('positions outside 0..1 clamp to the nearest edge', () {
      final AvatarSettings s = AvatarSettings.fromJson(<String, dynamic>{
        'posX': -0.5,
        'posY': 7,
      });
      expect(s.posX, 0);
      expect(s.posY, 1);
      expect(
        AvatarSettings.fromJson(<String, dynamic>{'posX': 'x'}).posX,
        AvatarSettings.defaultPosX,
      );
    });

    test('missing/invalid fields fall back to defaults, never crash', () {
      final AvatarSettings s = AvatarSettings.fromJson(<String, dynamic>{});
      expect(s.enabled, isTrue);
      expect(s.posX, AvatarSettings.defaultPosX);
      expect(s.media, isEmpty);
      // Missing enabled flag defaults ON: the companion ships visible.
      expect(
        AvatarSettings.fromJson(<String, dynamic>{'enabled': null}).enabled,
        isTrue,
      );
    });

    test('copyWith keeps untouched fields and clamps new fractions', () {
      final AvatarSettings base = AvatarSettings(
        media: <AvatarAction, AvatarMedia>{
          AvatarAction.idle: const AvatarMedia(
            kind: AvatarMediaKind.photo,
            path: '/a.jpg',
          ),
        },
      );
      final AvatarSettings next = base.copyWith(enabled: false, posX: 2);
      expect(next.enabled, isFalse);
      expect(
        next.posX,
        1,
        reason: 'posX copyWith clamps to the edge (int coerces)',
      );
      expect(next.posY, base.posY);
      expect(next.media, base.media, reason: 'media survives untouched');
    });
  });

  group('PrefsAvatarRepository', () {
    test('saves and reloads the full state', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final PrefsAvatarRepository repo = await PrefsAvatarRepository.create();
      expect(repo.load().enabled, isTrue, reason: 'fresh install defaults');

      await repo.save(
        AvatarSettings(
          enabled: false,
          posX: 0.3,
          posY: 0.66,
          media: <AvatarAction, AvatarMedia>{
            AvatarAction.working: const AvatarMedia(
              kind: AvatarMediaKind.video,
              path: '/doc/avatar/avatar-working-1.mp4',
            ),
          },
        ),
      );
      final AvatarSettings loaded = PrefsAvatarRepository(
        (await SharedPreferences.getInstance()),
      ).load();
      expect(loaded.enabled, isFalse);
      expect(loaded.posX, 0.3);
      expect(loaded.posY, 0.66);
      expect(
        loaded.mediaFor(AvatarAction.working)?.kind,
        AvatarMediaKind.video,
      );
    });

    test(
      'corrupted JSON degrades to defaults instead of crashing boot',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          'zagents.avatar.v1': '{"enabled": tru',
        });
        final PrefsAvatarRepository repo = await PrefsAvatarRepository.create();
        expect(repo.load().enabled, isTrue);
        expect(repo.load().media, isEmpty);
      },
    );
  });

  group('AvatarController', () {
    late MemoryAvatarRepository repo;
    late ProviderContainer container;

    setUp(() {
      repo = MemoryAvatarRepository();
      container = ProviderContainer(
        overrides: <Override>[avatarRepositoryProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);
    });

    AvatarController controller() => container.read(avatarProvider.notifier);

    test('builds from the repository', () {
      repo._force(AvatarSettings(enabled: false));
      expect(container.read(avatarProvider).enabled, isFalse);
    });

    test('setEnabled persists through the repository', () async {
      await controller().setEnabled(false);
      expect(container.read(avatarProvider).enabled, isFalse);
      expect(repo.load().enabled, isFalse);
    });

    test('setPosition clamps and persists exactly the drag result', () async {
      await controller().setPosition(0.25, 0.75);
      expect(repo.load().posX, 0.25);
      expect(repo.load().posY, 0.75);

      await controller().setPosition(-1, 42);
      expect(repo.load().posX, 0, reason: 'kept inside the screen');
      expect(repo.load().posY, 1);
    });

    test('resetPosition restores the default anchor', () async {
      await controller().setPosition(0.1, 0.1);
      await controller().resetPosition();
      expect(repo.load().posX, AvatarSettings.defaultPosX);
      expect(repo.load().posY, AvatarSettings.defaultPosY);
    });

    test(
      'setMedia adds/replaces per action without touching the others',
      () async {
        const AvatarMedia idle = AvatarMedia(
          kind: AvatarMediaKind.photo,
          path: '/idle.jpg',
        );
        const AvatarMedia idleNew = AvatarMedia(
          kind: AvatarMediaKind.animation,
          path: '/idle.gif',
        );
        const AvatarMedia work = AvatarMedia(
          kind: AvatarMediaKind.video,
          path: '/work.mp4',
        );
        await controller().setMedia(AvatarAction.idle, idle);
        await controller().setMedia(AvatarAction.working, work);
        expect(
          container.read(avatarProvider).mediaFor(AvatarAction.idle),
          idle,
        );

        await controller().setMedia(AvatarAction.idle, idleNew);
        final AvatarSettings state = container.read(avatarProvider);
        expect(state.mediaFor(AvatarAction.idle), idleNew);
        expect(state.mediaFor(AvatarAction.working), work);
        expect(state.media.length, 2);
      },
    );

    test('clearMedia drops one entry only', () async {
      const AvatarMedia work = AvatarMedia(
        kind: AvatarMediaKind.photo,
        path: '/w.jpg',
      );
      const AvatarMedia chat = AvatarMedia(
        kind: AvatarMediaKind.photo,
        path: '/c.jpg',
      );
      await controller().setMedia(AvatarAction.working, work);
      await controller().setMedia(AvatarAction.chatting, chat);
      await controller().clearMedia(AvatarAction.working);
      final AvatarSettings state = container.read(avatarProvider);
      expect(state.mediaFor(AvatarAction.working), isNull);
      expect(state.mediaFor(AvatarAction.chatting), chat);
    });
  });
}

/// Test seam: forces the memory repository's stored state before the
/// controller reads it. [save] has no awaits inside, so the state is
/// applied synchronously.
extension on MemoryAvatarRepository {
  void _force(AvatarSettings state) => unawaited(save(state));
}
