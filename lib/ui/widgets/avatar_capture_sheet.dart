import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/avatar.dart';
import '../../services/avatar_media_service.dart';
import '../../services/avatar_repository.dart' show AvatarController;
import 'app_message.dart';

/// v1.61.0 — one of the five capture/import choices the sheet offers.
enum AvatarCaptureChoice {
  cameraPhoto,
  cameraVideo,
  galleryImage,
  galleryVideo,
  clear,
}

/// Terminal state of a capture/import execution — the UI layer maps
/// this onto localized feedback; the flow itself never needs context.
enum AvatarCaptureOutcome {
  /// A media file was stored and persisted for the action.
  saved,

  /// The action's media entry (and its file) were removed.
  cleared,

  /// The picker or the store failed — show the error message.
  failed,

  /// The user dismissed the picker; nothing changed, nothing to report.
  cancelled,
}

/// Executes one capture choice for [action] end-to-end:
/// service pick/copy/store, then the controller persist. Shared by the
/// bubble's pencil badge and the settings screen so both behave
/// byte-identically (delete-old-after-new-confirmed included).
Future<AvatarCaptureOutcome> runAvatarCapture({
  required WidgetRef ref,
  required AvatarAction action,
  required AvatarCaptureChoice choice,
}) async {
  final AvatarMediaService service = ref.read(avatarMediaServiceProvider);
  final AvatarController controller = ref.read(avatarProvider.notifier);
  final AvatarMedia? current = ref.read(avatarProvider).mediaFor(action);

  if (choice == AvatarCaptureChoice.clear) {
    if (current != null) {
      await service.deleteStored(current);
      await controller.clearMedia(action);
      return AvatarCaptureOutcome.cleared;
    }
    return AvatarCaptureOutcome.cancelled;
  }

  final (AvatarMediaKind kind, bool fromCamera) = switch (choice) {
    AvatarCaptureChoice.cameraPhoto => (AvatarMediaKind.photo, true),
    AvatarCaptureChoice.cameraVideo => (AvatarMediaKind.video, true),
    AvatarCaptureChoice.galleryImage => (AvatarMediaKind.photo, false),
    AvatarCaptureChoice.galleryVideo => (AvatarMediaKind.video, false),
    AvatarCaptureChoice.clear => (AvatarMediaKind.photo, true), // unreachable
  };

  final AvatarCaptureResult result = await service.capture(
    action: action,
    kind: kind,
    fromCamera: fromCamera,
    replaces: current?.path,
  );
  if (!result.ok) {
    return result.errorType == AvatarCaptureErrorType.cancelled
        ? AvatarCaptureOutcome.cancelled
        : AvatarCaptureOutcome.failed;
  }
  await controller.setMedia(action, result.media!);
  return AvatarCaptureOutcome.saved;
}

/// Maps a capture outcome onto the localized feedback dialog; cancelled
/// is silent on purpose (the user closed the picker, nothing to say).
void handleAvatarCaptureOutcome(
  BuildContext context,
  AvatarCaptureOutcome outcome,
) {
  if (outcome == AvatarCaptureOutcome.cancelled) return;
  final AppStrings strings = stringsOf(context);
  switch (outcome) {
    case AvatarCaptureOutcome.saved:
      showAppMessage(context, strings.avatarSaved);
    case AvatarCaptureOutcome.cleared:
      showAppMessage(context, strings.avatarCleared);
    case AvatarCaptureOutcome.failed:
      showAppMessage(context, strings.avatarCaptureFailed, error: true);
    case AvatarCaptureOutcome.cancelled:
      break;
  }
}

/// The shared capture sheet: how a single [AvatarAction] gets its media.
///
/// Pure UI on purpose — the CALLER executes the picked choice through
/// [AvatarMediaService] (the bubble's pencil badge and the avatar
/// settings screen both ride this sheet), so the sheet itself never
/// touches a platform channel and renders in widget tests unchanged.
Future<AvatarCaptureChoice?> showAvatarCaptureSheet(
  BuildContext context, {
  required AvatarAction action,
  required bool hasMedia,
}) {
  return showModalBottomSheet<AvatarCaptureChoice>(
    context: context,
    builder: (BuildContext sheetContext) => _AvatarCaptureSheet(
      strings: stringsOf(sheetContext),
      action: action,
      hasMedia: hasMedia,
    ),
  );
}

class _AvatarCaptureSheet extends StatelessWidget {
  const _AvatarCaptureSheet({
    required this.strings,
    required this.action,
    required this.hasMedia,
  });

  final AppStrings strings;
  final AvatarAction action;
  final bool hasMedia;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              strings.avatarCaptureFor(avatarActionLabel(strings, action)),
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
          ListTile(
            key: const Key('avatar-choice-camera-photo'),
            leading: const Icon(Icons.photo_camera_outlined),
            title: Text(strings.avatarChoiceCameraPhoto),
            onTap: () =>
                Navigator.of(context).pop(AvatarCaptureChoice.cameraPhoto),
          ),
          ListTile(
            key: const Key('avatar-choice-camera-video'),
            leading: const Icon(Icons.videocam_outlined),
            title: Text(strings.avatarChoiceCameraVideo),
            onTap: () =>
                Navigator.of(context).pop(AvatarCaptureChoice.cameraVideo),
          ),
          ListTile(
            key: const Key('avatar-choice-gallery-image'),
            leading: const Icon(Icons.image_outlined),
            title: Text(strings.avatarChoiceGalleryImage),
            onTap: () =>
                Navigator.of(context).pop(AvatarCaptureChoice.galleryImage),
          ),
          ListTile(
            key: const Key('avatar-choice-gallery-video'),
            leading: const Icon(Icons.movie_outlined),
            title: Text(strings.avatarChoiceGalleryVideo),
            onTap: () =>
                Navigator.of(context).pop(AvatarCaptureChoice.galleryVideo),
          ),
          if (hasMedia)
            ListTile(
              key: const Key('avatar-choice-clear'),
              leading: const Icon(Icons.delete_outline_rounded),
              title: Text(strings.avatarChoiceClear),
              onTap: () => Navigator.of(context).pop(AvatarCaptureChoice.clear),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

/// Display name of an activity — the one place labels map onto the model
/// (the l10n can't be imported from the model file without a cycle).
String avatarActionLabel(AppStrings strings, AvatarAction action) =>
    switch (action) {
      AvatarAction.idle => strings.avatarActionIdle,
      AvatarAction.working => strings.avatarActionWorking,
      AvatarAction.thinking => strings.avatarActionThinking,
      AvatarAction.chatting => strings.avatarActionChatting,
    };

/// The bubble's status pill text ("is working" style, after the
/// reference card from the design screenshots).
String avatarStatusLabel(AppStrings strings, AvatarAction action) =>
    switch (action) {
      AvatarAction.idle => strings.avatarStatusIdle,
      AvatarAction.working => strings.avatarStatusWorking,
      AvatarAction.thinking => strings.avatarStatusThinking,
      AvatarAction.chatting => strings.avatarStatusChatting,
    };

/// Media-kind label for the settings rows.
String avatarKindLabel(AppStrings strings, AvatarMediaKind kind) =>
    switch (kind) {
      AvatarMediaKind.photo => strings.avatarKindPhoto,
      AvatarMediaKind.animation => strings.avatarKindAnimation,
      AvatarMediaKind.video => strings.avatarKindVideo,
    };

/// Themed fallback icon per activity — what the circle shows before
/// any media is assigned (the companion is useful out of the box).
IconData avatarFallbackIcon(AvatarAction action) => switch (action) {
  AvatarAction.idle => Icons.weekend_rounded,
  AvatarAction.working => Icons.laptop_mac_rounded,
  AvatarAction.thinking => Icons.psychology_rounded,
  AvatarAction.chatting => Icons.forum_rounded,
};
