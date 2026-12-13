import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:zagents/models/avatar.dart';
import 'package:zagents/services/avatar_media_service.dart';

/// v1.61.0 — the avatar capture/store pipeline against scripted pickers
/// and real temp directories (plain-async unit zone, the same
/// conventions as attachment_service_test): camera photo, gallery image
/// (GIF promotes to animation), camera/gallery video, cancel, failure,
/// the replace-deletes-old-only-after-new-confirmed rule, and the
/// clear-path file cleanup.
void main() {
  late Directory tempDir;
  late Directory baseDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_avatar_svc');
    baseDir = await Directory('${tempDir.path}/base').create();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// Writes a real source file and hands the picker an [XFile] for it.
  XFile sourceFile(String name, {String content = 'x'}) {
    final File file = File('${tempDir.path}/$name');
    file.writeAsStringSync(content);
    return XFile(file.path);
  }

  AvatarMediaService service({
    Future<XFile?> Function()? cameraPhoto,
    Future<XFile?> Function()? cameraVideo,
    Future<XFile?> Function()? galleryImage,
    Future<XFile?> Function()? galleryVideo,
  }) => AvatarMediaService(
    resolveBaseDir: () async => baseDir,
    pickCameraPhoto: cameraPhoto ?? () async => null,
    pickCameraVideo: cameraVideo ?? () async => null,
    pickGalleryImage: galleryImage ?? () async => null,
    pickGalleryVideo: galleryVideo ?? () async => null,
  );

  test('camera photo is stored per action with kind photo', () async {
    final AvatarMediaService svc = service(
      cameraPhoto: () async => sourceFile('cam-2026.jpg', content: 'jpeg-data'),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.working,
      kind: AvatarMediaKind.photo,
      fromCamera: true,
    );
    expect(result.ok, isTrue, reason: result.errorMessage ?? '');
    final AvatarMedia media = result.media!;
    expect(media.kind, AvatarMediaKind.photo);
    expect(media.path, contains('/avatar/'));
    expect(media.path, contains('avatar-working-'));
    expect(media.path.endsWith('.jpg'), isTrue);
    expect(File(media.path).readAsStringSync(), 'jpeg-data');
  });

  test(
    'a picked GIF promotes to kind animation (plays inside the bubble)',
    () async {
      final AvatarMediaService svc = service(
        galleryImage: () async => sourceFile('reaction.gif', content: 'GIF89a'),
      );
      final AvatarCaptureResult result = await svc.capture(
        action: AvatarAction.chatting,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
      );
      expect(result.ok, isTrue);
      expect(result.media!.kind, AvatarMediaKind.animation);
      expect(result.media!.path.endsWith('.gif'), isTrue);
    },
  );

  test('a picked plain image stays kind photo', () async {
    final AvatarMediaService svc = service(
      galleryImage: () async => sourceFile('portrait.png'),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.idle,
      kind: AvatarMediaKind.photo,
      fromCamera: false,
    );
    expect(result.ok, isTrue);
    expect(result.media!.kind, AvatarMediaKind.photo);
  });

  test('camera video stores kind video with the source extension', () async {
    final AvatarMediaService svc = service(
      cameraVideo: () async => sourceFile('clip.mp4', content: 'vid'),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.thinking,
      kind: AvatarMediaKind.video,
      fromCamera: true,
    );
    expect(result.ok, isTrue);
    expect(result.media!.kind, AvatarMediaKind.video);
    expect(result.media!.path.endsWith('.mp4'), isTrue);
    expect(File(result.media!.path).readAsStringSync(), 'vid');
  });

  test('a picker returning null is a cancel, not a failure', () async {
    final AvatarMediaService svc = service();
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.idle,
      kind: AvatarMediaKind.photo,
      fromCamera: false,
    );
    expect(result.ok, isFalse);
    expect(result.errorType, AvatarCaptureErrorType.cancelled);
  });

  test(
    'a throwing picker surfaces a failure result, never an exception',
    () async {
      final AvatarMediaService svc = service(
        galleryImage: () async => throw const OSError('no plugin'),
      );
      final AvatarCaptureResult result = await svc.capture(
        action: AvatarAction.idle,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
      );
      expect(result.ok, isFalse);
      expect(result.errorType, AvatarCaptureErrorType.failed);
      expect(result.errorMessage, contains('picker failed'));
    },
  );

  test('a picked path that vanished is a failure, not a crash', () async {
    final AvatarMediaService svc = service(
      galleryImage: () async => XFile('${tempDir.path}/gone.jpg'),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.idle,
      kind: AvatarMediaKind.photo,
      fromCamera: false,
    );
    expect(result.ok, isFalse);
    expect(result.errorType, AvatarCaptureErrorType.failed);
    expect(result.errorMessage, contains('missing'));
  });

  test(
    're-capture deletes the old file only after the new one is stored',
    () async {
      final AvatarMediaService svc = service(
        galleryImage: () async => sourceFile('first.png', content: 'one'),
      );
      final AvatarCaptureResult first = await svc.capture(
        action: AvatarAction.working,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
      );
      expect(first.ok, isTrue);
      expect(File(first.media!.path).existsSync(), isTrue);

      final AvatarMediaService secondSvc = service(
        galleryImage: () async => sourceFile('second.jpg', content: 'two'),
      );
      final AvatarCaptureResult second = await secondSvc.capture(
        action: AvatarAction.working,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
        replaces: first.media!.path,
      );
      expect(second.ok, isTrue);
      expect(File(second.media!.path).existsSync(), isTrue);
      expect(File(second.media!.path).readAsStringSync(), 'two');
      expect(
        File(first.media!.path).existsSync(),
        isFalse,
        reason: 'the replaced media file must not linger',
      );
    },
  );

  test('deleteStored removes the file and tolerates a missing one', () async {
    final AvatarMediaService svc = service(
      galleryImage: () async => sourceFile('gone-soon.jpg'),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.idle,
      kind: AvatarMediaKind.photo,
      fromCamera: false,
    );
    final File file = File(result.media!.path);
    expect(file.existsSync(), isTrue);

    await svc.deleteStored(result.media!);
    expect(file.existsSync(), isFalse);

    // Idempotent: deleting again (file already gone) never throws.
    await svc.deleteStored(result.media!);
    await svc.deleteStored(
      const AvatarMedia(kind: AvatarMediaKind.photo, path: ''),
    );
  });

  test(
    'each action stores its own file — different actions never share',
    () async {
      final AvatarMediaService svc = service(
        galleryImage: () async => sourceFile('shared-name.jpg'),
      );
      final AvatarCaptureResult a = await svc.capture(
        action: AvatarAction.idle,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
      );
      final AvatarCaptureResult b = await svc.capture(
        action: AvatarAction.chatting,
        kind: AvatarMediaKind.photo,
        fromCamera: false,
      );
      expect(a.media!.path, isNot(b.media!.path));
      expect(File(a.media!.path).existsSync(), isTrue);
      expect(File(b.media!.path).existsSync(), isTrue);
    },
  );

  test('oversized sources are refused before being stored', () async {
    final File big = File('${tempDir.path}/big.mp4');
    final List<int> bytes = List<int>.filled(65 * 1024 * 1024, 0);
    big.writeAsBytesSync(bytes);
    final AvatarMediaService svc = service(
      galleryVideo: () async => XFile(big.path),
    );
    final AvatarCaptureResult result = await svc.capture(
      action: AvatarAction.idle,
      kind: AvatarMediaKind.video,
      fromCamera: false,
    );
    expect(result.ok, isFalse);
    expect(result.errorType, AvatarCaptureErrorType.failed);
    expect(result.errorMessage, contains('too large'));
  });
}
