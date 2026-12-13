import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/avatar.dart';
import '../theme.dart';
import '../widgets/app_message.dart';
import '../widgets/avatar_capture_sheet.dart';

/// v1.61.0 — the avatar manager screen.
///
/// Master show/hide switch (the same switch the Settings screen
/// carries), a reset-position tile for the remembered drag spot, and
/// one row per activity: what the floating bubble shows while the
/// agent works, while a voice call thinks/talks, and while nothing is
/// going on. Every row opens the shared capture sheet (camera photo /
/// camera video / local photo-GIF / local video / remove) and the
/// outcome lands as the localized feedback dialog; every change
/// persists immediately through [AvatarController].
class AvatarSettingsScreen extends ConsumerWidget {
  const AvatarSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final AvatarSettings settings = ref.watch(avatarProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.avatarSettingsTitle)),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            _sectionTitle(strings.avatarSectionTitle),
            _card(
              context: context,
              child: SwitchListTile(
                key: const Key('avatar-show-toggle'),
                contentPadding: EdgeInsets.zero,
                title: Text(strings.avatarShowTitle),
                subtitle: Text(
                  strings.avatarShowSubtitle,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
                value: settings.enabled,
                onChanged: (bool value) =>
                    ref.read(avatarProvider.notifier).setEnabled(value),
              ),
            ),
            const SizedBox(height: 16),

            _sectionTitle(strings.avatarResetPosition),
            _card(
              context: context,
              child: ListTile(
                key: const Key('avatar-reset-position-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.open_with_rounded),
                title: Text(strings.avatarResetPosition),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  ref.read(avatarProvider.notifier).resetPosition();
                  showAppMessage(context, strings.avatarPositionReset);
                },
              ),
            ),
            const SizedBox(height: 16),

            _sectionTitle(strings.avatarTileTitle),
            for (final AvatarAction action in AvatarAction.values) ...<Widget>[
              _card(
                context: context,
                child: _ActionTile(action: action),
              ),
              const SizedBox(height: 12),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: 8),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
    ),
  );

  Widget _card({required BuildContext context, required Widget child}) =>
      Container(
        decoration: BoxDecoration(
          color: context.zSurface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: context.zBorder),
        ),
        // Material so ListTiles can paint their ink on a proper
        // ancestor (same guard as the main Settings screen's _card).
        child: Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: child,
          ),
        ),
      );
}

/// One activity row: preview circle (stored media or the themed
/// fallback icon), the activity label + when-it-shows subtitle, the
/// kind chip, and the tap → capture sheet flow.
class _ActionTile extends ConsumerWidget {
  const _ActionTile({required this.action});

  final AvatarAction action;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final AvatarMedia? media = ref.watch(
      avatarProvider.select((AvatarSettings s) => s.media[action]),
    );
    final String subtitle = media == null
        ? strings.avatarWhenOf(action)
        : avatarKindLabel(strings, media.kind);
    return ListTile(
      key: Key('avatar-action-${action.wireName}'),
      contentPadding: EdgeInsets.zero,
      leading: _Preview(action: action, media: media),
      title: Text(avatarActionLabel(strings, action)),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 12, color: palette.muted),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: media == null
          ? const Icon(Icons.add_a_photo_outlined, size: 20)
          : const Icon(Icons.chevron_right_rounded),
      onTap: () => _openCaptureSheet(context, ref),
    );
  }

  Future<void> _openCaptureSheet(BuildContext context, WidgetRef ref) async {
    final AvatarCaptureChoice? choice = await showAvatarCaptureSheet(
      context,
      action: action,
      hasMedia: ref.read(avatarProvider).mediaFor(action) != null,
    );
    if (choice == null || !context.mounted) return;
    final AvatarCaptureOutcome outcome = await runAvatarCapture(
      ref: ref,
      action: action,
      choice: choice,
    );
    if (!context.mounted) return;
    handleAvatarCaptureOutcome(context, outcome);
  }
}

/// 44dp preview circle. Videos deliberately render a poster-ish icon
/// here — the looping player exists only inside the bubble (a screen
/// full of live players would grind scroll and tests alike).
class _Preview extends StatelessWidget {
  const _Preview({required this.action, this.media});

  final AvatarAction action;
  final AvatarMedia? media;

  @override
  Widget build(BuildContext context) {
    final bool hasMedia = media != null && media!.hasFile;
    return Container(
      key: Key('avatar-preview-${action.wireName}'),
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: context.zSurfaceAlt,
        border: Border.all(color: context.zBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: !hasMedia
          ? Icon(avatarFallbackIcon(action), size: 20, color: context.zMuted)
          : media!.kind == AvatarMediaKind.video
          ? const Icon(Icons.videocam_rounded, size: 20)
          : Image.file(
              File(media!.path),
              fit: BoxFit.cover,
              width: 44,
              height: 44,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) =>
                  Icon(avatarFallbackIcon(action), size: 20),
            ),
    );
  }
}

/// The when-it-shows subtitle for an activity.
extension on AppStrings {
  String avatarWhenOf(AvatarAction action) => switch (action) {
    AvatarAction.idle => avatarWhenIdle,
    AvatarAction.working => avatarWhenWorking,
    AvatarAction.thinking => avatarWhenThinking,
    AvatarAction.chatting => avatarWhenChatting,
  };
}
