import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../models/avatar.dart';

/// Signature of every injected picker — mirrors AttachmentService's
/// [PickImage] seam: returning null means the user cancelled, and the
/// production implementations (used only on real devices) wrap
/// image_picker. Tests inject fakes; no platform channel is ever
/// touched in a test zone.
typedef PickAvatarFile = Future<XFile?> Function();

/// Resolves the app documents directory the avatar media folder lives
/// under. Injected for tests (di wires it to documentsDirProvider).
typedef ResolveAvatarDir = Future<Directory> Function();

/// Why a capture/import ended. The service NEVER throws for expected
/// outcomes — both are values, check [AvatarCaptureResult.ok] first.
enum AvatarCaptureErrorType {
  /// The user dismissed the camera/gallery picker (nothing selected).
  cancelled,

  /// The picker plugin is unavailable (missing platform, dead camera
  /// app) or the picked file could not be read or stored.
  failed,
}

/// Outcome of [AvatarMediaService.capture] — success carries the
/// stored [AvatarMedia] (kind resolved from the source file), failure
/// carries the error type for the UI's localized message.
class AvatarCaptureResult {
  const AvatarCaptureResult._({this.media, this.errorType, this.errorMessage});

  factory AvatarCaptureResult.success(AvatarMedia media) =>
      AvatarCaptureResult._(media: media);

  factory AvatarCaptureResult.failure(
    AvatarCaptureErrorType type,
    String message,
  ) => AvatarCaptureResult._(errorType: type, errorMessage: message);

  /// Stored media; non-null only on success.
  final AvatarMedia? media;

  /// Failure category; null on success.
  final AvatarCaptureErrorType? errorType;

  /// Human-readable failure detail; null on success.
  final String? errorMessage;

  /// True when a file was picked, validated and stored.
  bool get ok => errorType == null;
}

/// Captures and stores the per-activity avatar media.
///
/// Pipeline ([capture]):
///  1. run the injected picker for the requested source (camera or
///     local/gallery, photo or video); null => cancelled result,
///  2. resolve the kind from the picked file's extension: GIF files
///     become [AvatarMediaKind.animation] (Flutter's image codec plays
///     them natively inside the bubble), everything else photo-ish is
///     [AvatarMediaKind.photo], videos are [AvatarMediaKind.video],
///  3. copy the file into `<documents>/avatar/` under a per-action
///     name (app-private storage, so the media survives picker temp
///     cleanups and reboots), then delete the file it replaces when the
///     copy is confirmed — a crash mid-way can never lose the old
///     media,
///  4. hand back the [AvatarMedia] for the controller to persist.
///
/// The camera/gallery split is four injectable seams exactly like the
/// attachment service: production wires image_picker (`pickImage` /
/// `pickVideo` with NO maxWidth/quality arguments, so an animated GIF
/// passes through byte-for-byte instead of being re-encoded), tests
/// inject scripted files.
class AvatarMediaService {
  AvatarMediaService({
    ResolveAvatarDir? resolveBaseDir,
    PickAvatarFile? pickCameraPhoto,
    PickAvatarFile? pickCameraVideo,
    PickAvatarFile? pickGalleryImage,
    PickAvatarFile? pickGalleryVideo,
  }) : resolveBaseDir = resolveBaseDir ?? getApplicationDocumentsDirectory,
       pickCameraPhoto = pickCameraPhoto ?? _defaultPickCameraPhoto,
       pickCameraVideo = pickCameraVideo ?? _defaultPickCameraVideo,
       pickGalleryImage = pickGalleryImage ?? _defaultPickGalleryImage,
       pickGalleryVideo = pickGalleryVideo ?? _defaultPickGalleryVideo;

  /// Documents root the [dirName] folder is created inside.
  final ResolveAvatarDir resolveBaseDir;

  final PickAvatarFile pickCameraPhoto;
  final PickAvatarFile pickCameraVideo;
  final PickAvatarFile pickGalleryImage;
  final PickAvatarFile pickGalleryVideo;

  /// Subfolder inside the documents root holding the avatar media.
  static const String dirName = 'avatar';

  /// Hard cap for a picked source file (videos especially). Kept
  /// deliberately generous — the media plays from local storage, it
  /// never uploads anywhere.
  static const int maxSourceBytes = 64 * 1024 * 1024;

  static Future<XFile?> _defaultPickCameraPhoto() =>
      ImagePicker().pickImage(source: ImageSource.camera);

  static Future<XFile?> _defaultPickCameraVideo() =>
      ImagePicker().pickVideo(source: ImageSource.camera);

  /// No maxWidth/maxHeight/imageQuality on purpose: any re-encode
  /// flattens an animated GIF to a still JPEG.
  static Future<XFile?> _defaultPickGalleryImage() =>
      ImagePicker().pickImage(source: ImageSource.gallery);

  static Future<XFile?> _defaultPickGalleryVideo() =>
      ImagePicker().pickVideo(source: ImageSource.gallery);

  /// Picks and stores the media for [action].
  ///
  /// [kind] selects the picker family: [AvatarMediaKind.photo] runs a
  /// camera-photo or gallery-image pick (the gallery image is promoted
  /// to [AvatarMediaKind.animation] when the picked file is a GIF),
  /// [AvatarMediaKind.video] runs a camera-video or gallery-video pick.
  /// [fromCamera] picks the source. [replaces] is the action's previous
  /// stored path — the old file is deleted only after the new one is
  /// confirmed on disk.
  Future<AvatarCaptureResult> capture({
    required AvatarAction action,
    required AvatarMediaKind kind,
    required bool fromCamera,
    String? replaces,
  }) async {
    final PickAvatarFile pick;
    switch (kind) {
      case AvatarMediaKind.photo:
        pick = fromCamera ? pickCameraPhoto : pickGalleryImage;
      case AvatarMediaKind.animation:
        // Animations only come from picked image files (a camera photo
        // is never animated) — same gallery picker as photo.
        pick = pickGalleryImage;
      case AvatarMediaKind.video:
        pick = fromCamera ? pickCameraVideo : pickGalleryVideo;
    }

    final XFile? picked;
    try {
      picked = await pick();
    } catch (error) {
      // Missing plugin / dead camera app / platform refused — a
      // cancelled-looking outcome with the reason preserved.
      return AvatarCaptureResult.failure(
        AvatarCaptureErrorType.failed,
        'picker failed: $error',
      );
    }
    if (picked == null) {
      return AvatarCaptureResult.failure(
        AvatarCaptureErrorType.cancelled,
        'cancelled',
      );
    }

    final File source = File(picked.path);
    try {
      if (!await source.exists()) {
        return AvatarCaptureResult.failure(
          AvatarCaptureErrorType.failed,
          'picked file missing: ${picked.path}',
        );
      }
      if (await source.length() > maxSourceBytes) {
        return AvatarCaptureResult.failure(
          AvatarCaptureErrorType.failed,
          'file too large (${await source.length()} bytes)',
        );
      }

      final Directory base = await resolveBaseDir();
      final Directory dir = Directory('${base.path}/$dirName');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final AvatarMediaKind resolved = _kindFor(picked.path, fallback: kind);
      final String ext = _extensionOf(picked.path, resolved);
      final String target =
          '${dir.path}/avatar-${action.wireName}-${_stamp()}.$ext';
      await source.copy(target);

      // Old file first on success only: a crash between copy and delete
      // leaves two files but the settings still point at the working
      // old one until the controller persists the new path.
      if (replaces != null &&
          replaces.isNotEmpty &&
          replaces != target &&
          await File(replaces).exists()) {
        try {
          await File(replaces).delete();
        } catch (_) {
          // Best-effort cleanup — an orphaned old file is harmless.
        }
      }

      return AvatarCaptureResult.success(
        AvatarMedia(kind: resolved, path: target),
      );
    } catch (error) {
      return AvatarCaptureResult.failure(
        AvatarCaptureErrorType.failed,
        'store failed: $error',
      );
    }
  }

  /// Deletes the stored file behind [media] (Settings → remove media).
  /// Best-effort by design: a file already gone is a success, and the
  /// controller clears the entry regardless.
  Future<void> deleteStored(AvatarMedia media) async {
    if (!media.hasFile) return;
    try {
      final File file = File(media.path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Never surface as an app error — the entry is cleared anyway.
    }
  }

  /// GIFs picked from the gallery become [AvatarMediaKind.animation]
  /// (they animate inside the bubble); everything else keeps the
  /// requested family (camera photos are photo, picked videos video).
  static AvatarMediaKind _kindFor(
    String path, {
    required AvatarMediaKind fallback,
  }) {
    final String lower = path.toLowerCase();
    if (lower.endsWith('.gif')) return AvatarMediaKind.animation;
    return fallback;
  }

  /// Storage extension: keep the picked file's own extension when it
  /// looks sane, otherwise synthesize one from the kind so the file
  /// stays recognizable on disk.
  static String _extensionOf(String path, AvatarMediaKind kind) {
    final int dot = path.lastIndexOf('.');
    if (dot >= 0 && dot >= path.length - 6) {
      final String ext = path.substring(dot + 1).toLowerCase();
      final bool sane = RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext);
      if (sane) return ext;
    }
    return switch (kind) {
      AvatarMediaKind.photo => 'jpg',
      AvatarMediaKind.animation => 'gif',
      AvatarMediaKind.video => 'mp4',
    };
  }

  static String _stamp() {
    final DateTime now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}'
        '-${two(now.hour)}${two(now.minute)}${two(now.second)}'
        '-${now.millisecond % 10000}';
  }
}
