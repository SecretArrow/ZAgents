import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/avatar.dart';
import '../../services/agent_controller.dart' show ChatState;
import '../../services/voice_call_controller.dart'
    show VoiceCallPhase, VoiceCallState, voiceCallControllerProvider;
import '../screens/avatar_settings_screen.dart';
import '../theme.dart';
import 'avatar_capture_sheet.dart';

/// v1.61.0 — the floating avatar companion.
///
/// A small draggable bubble that floats above the home shell and mirrors
/// the app's current activity (see [deriveAvatarAction]): a photo, an
/// animated GIF or a looping muted video per activity — each captured
/// via camera or picked from local files in Settings. The master
/// show/hide switch lives in Settings (and the bubble's own menu), and
/// the drag position is remembered as overlay fractions so the same
/// relative spot survives rotation, resolution changes and restarts.
///
/// Design after the user's reference cards: a circular avatar with a
/// pencil (edit) badge at the bottom right and a status line ("is
/// working") below the circle.
///
/// Rendered as the last child of the home shell's root [Stack]; when
/// disabled it is a zero-size no-op so the chat layout is untouched.
class AvatarCompanion extends ConsumerWidget {
  const AvatarCompanion({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // NARROW watches only — the chat state streams ~20 emissions/second
    // while a reply is being generated; the bubble only cares whether a
    // run is live, the voice call only about its phase.
    final bool chatRunning = ref.watch(
      chatControllerProvider.select((ChatState s) => s.isRunning),
    );
    final VoiceCallPhase callPhase = ref.watch(
      voiceCallControllerProvider.select((VoiceCallState s) => s.phase),
    );
    final AvatarSettings settings = ref.watch(avatarProvider);
    if (!settings.enabled) return const SizedBox.shrink();
    final AvatarAction action = deriveAvatarAction(
      chatRunning: chatRunning,
      voiceCallActive: callPhase != VoiceCallPhase.ended,
      voiceThinking: callPhase == VoiceCallPhase.thinking,
    );

    return AvatarBubble(
      key: const Key('avatar-companion'),
      action: action,
      media: settings.mediaFor(action),
      posX: settings.posX,
      posY: settings.posY,
      onPositionChanged: (double x, double y) =>
          ref.read(avatarProvider.notifier).setPosition(x, y),
      onOpenPicker: () => _openCaptureFlow(context, ref, action),
      onOpenMenu: () => _openMenu(context, ref, action),
    );
  }

  /// Pencil-badge tap: capture/replace the media for the CURRENT
  /// activity (the badge is the shortcut for "change what you see now",
  /// exactly like the reference card's edit icon).
  Future<void> _openCaptureFlow(
    BuildContext context,
    WidgetRef ref,
    AvatarAction action,
  ) async {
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

  /// Bubble tap: the companion's quick menu.
  Future<void> _openMenu(
    BuildContext context,
    WidgetRef ref,
    AvatarAction action,
  ) async {
    final AppStrings strings = stringsOf(context);
    final _AvatarMenuChoice? choice =
        await showModalBottomSheet<_AvatarMenuChoice>(
          context: context,
          builder: (BuildContext sheetContext) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ListTile(
                  key: const Key('avatar-menu-change-media'),
                  leading: const Icon(Icons.add_a_photo_outlined),
                  title: Text(strings.avatarMenuChangeMedia),
                  onTap: () =>
                      Navigator.of(sheetContext).pop(_AvatarMenuChoice.media),
                ),
                ListTile(
                  key: const Key('avatar-menu-settings'),
                  leading: const Icon(Icons.settings_outlined),
                  title: Text(strings.avatarMenuSettings),
                  onTap: () =>
                      Navigator.of(sheetContext)
                          .pop(_AvatarMenuChoice.settings),
                ),
                ListTile(
                  key: const Key('avatar-menu-hide'),
                  leading: const Icon(Icons.visibility_off_outlined),
                  title: Text(strings.avatarMenuHide),
                  onTap: () =>
                      Navigator.of(sheetContext).pop(_AvatarMenuChoice.hide),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case _AvatarMenuChoice.media:
        unawaited(_openCaptureFlow(context, ref, action));
      case _AvatarMenuChoice.settings:
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const AvatarSettingsScreen()),
        );
      case _AvatarMenuChoice.hide:
        await ref.read(avatarProvider.notifier).setEnabled(false);
    }
  }
}

enum _AvatarMenuChoice { media, settings, hide }

/// The raw draggable bubble — public so widget tests drive gestures
/// against it directly with an explicit activity (no chat-state
/// plumbing needed), exactly like the module repair card pattern.
class AvatarBubble extends StatefulWidget {
  const AvatarBubble({
    super.key,
    required this.action,
    this.media,
    required this.posX,
    required this.posY,
    this.onPositionChanged,
    this.onOpenPicker,
    this.onOpenMenu,
  });

  /// Activity currently shown (drives the fallback icon + pill label).
  final AvatarAction action;

  /// Stored media for [action]; null renders the themed fallback icon.
  final AvatarMedia? media;

  /// Anchor fractions of the bubble's CENTER within its parent (0..1);
  /// rendering clamps, so any stored value stays inside the screen.
  final double posX;
  final double posY;

  /// Persist callback fired once per drag release (not per move).
  final void Function(double posX, double posY)? onPositionChanged;

  /// Pencil-badge tap.
  final VoidCallback? onOpenPicker;

  /// Bubble tap.
  final VoidCallback? onOpenMenu;

  @override
  State<AvatarBubble> createState() => _AvatarBubbleState();
}

class _AvatarBubbleState extends State<AvatarBubble> {
  /// Circle diameter in logical pixels.
  static const double _size = 88;

  /// Identifies the whole bubble box so drag math can read its real
  /// size (the pill stretches the height when a long status line
  /// scales down — the fractions must divide by the SLACK, not the
  /// parent, or the bubble would trail the finger).
  final GlobalKey _bubbleKey = GlobalKey();

  /// Live anchor while dragging / after adoption; [Align] re-anchors
  /// smoothly because every change is a fraction, not a pixel jump.
  late double _posX;
  late double _posY;

  /// True between pan start and end — external position updates (the
  /// Settings "reset position" tile) are adopted only when idle, and a
  /// drag is never clobbered by the settings echo of its own persist.
  bool _dragging = false;

  /// Bubble box read from the render tree inside the gesture callback —
  /// the ONLY legal moment to touch a render size (never during build).
  /// Called per move so the math never rides a stale pre-drag size: the
  /// pill's scaled height is what the vertical fraction divides by.
  Size _measuredBubble() {
    final BuildContext? bubbleContext = _bubbleKey.currentContext;
    final RenderObject? render = bubbleContext?.findRenderObject();
    if (render is RenderBox && render.hasSize) return render.size;
    return const Size(_size, _size);
  }

  @override
  void initState() {
    super.initState();
    _posX = clampFraction(widget.posX);
    _posY = clampFraction(widget.posY);
  }

  @override
  void didUpdateWidget(AvatarBubble old) {
    super.didUpdateWidget(old);
    if (_dragging) return;
    // Adopt external changes (reset tile, load) but never our own echo:
    // the persist callback round-trips the same fractions we already
    // hold, so the identity check skips them.
    if (widget.posX != old.posX) _posX = clampFraction(widget.posX);
    if (widget.posY != old.posY) _posY = clampFraction(widget.posY);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        final double height = constraints.maxHeight;
        return Align(
          alignment: FractionalOffset(_posX, _posY),
          child: GestureDetector(
            // Press-hold-move drags the bubble anywhere (tap stays a
            // tap: pan only claims the gesture once the pointer moves).
            onPanStart: (DragStartDetails _) {
              _dragging = true;
              HapticFeedback.selectionClick();
            },
            onPanUpdate: (DragUpdateDetails details) {
              // Align maps a fraction onto the parent's slack (parent
              // minus the bubble box), so the delta divides by the SAME
              // slack — that makes the bubble track the finger 1:1.
              final Size bubble = _measuredBubble();
              final double slackX = width - bubble.width;
              final double slackY = height - bubble.height;
              if (slackX <= 0 || slackY <= 0) return;
              setState(() {
                _posX = clampFraction(_posX + details.delta.dx / slackX);
                _posY = clampFraction(_posY + details.delta.dy / slackY);
              });
            },
            onPanEnd: (DragEndDetails _) => _persist(),
            onPanCancel: _persist,
            onTap: widget.onOpenMenu,
            child: _bubbleContent(context),
          ),
        );
      },
    );
  }

  void _persist() {
    if (!_dragging) return;
    _dragging = false;
    widget.onPositionChanged?.call(_posX, _posY);
  }

  Widget _bubbleContent(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    return Column(
      key: _bubbleKey,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          width: _size,
          height: _size,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              _circle(context),
              // Pencil badge — the reference card's edit affordance:
              // one tap opens the capture sheet for the CURRENT
              // activity.
              Positioned(
                right: -3,
                bottom: -3,
                child: GestureDetector(
                  key: const Key('avatar-pencil-badge'),
                  onTap: widget.onOpenPicker,
                  child: Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: kAccentColor,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        width: 2.5,
                      ),
                    ),
                    child: const Icon(
                      Icons.edit_rounded,
                      size: 15,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        // Pinned to the circle's width so the bubble box stays exactly
        // the circle wide — the pill scales itself down (FittedBox)
        // for long localized lines instead of widening the anchor.
        SizedBox(
          width: _size,
          child: Container(
            key: const Key('avatar-status-pill'),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: context.zSurfaceAlt,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: context.zBorder),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.circle,
                    size: 6,
                    color: widget.action == AvatarAction.idle
                        ? context.zMuted
                        : kAccentColor,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    avatarStatusLabel(strings, widget.action),
                    style: TextStyle(fontSize: 11.5, color: context.zMuted),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _circle(BuildContext context) {
    return Container(
      key: const Key('avatar-circle'),
      width: _size,
      height: _size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: widget.action == AvatarAction.idle
              ? context.zBorder
              : kAccentColor,
          width: 2.5,
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 14,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: ClipOval(child: _mediaOrFallback(context)),
    );
  }

  Widget _mediaOrFallback(BuildContext context) {
    final AvatarMedia? media = widget.media;
    if (media == null || !media.hasFile) return _fallbackIcon(context);
    switch (media.kind) {
      case AvatarMediaKind.photo:
      case AvatarMediaKind.animation:
        // Animated GIF/WebP plays natively through the image codec;
        // gaplessPlayback keeps the old frame during a re-decode, and
        // a deleted/unreadable file degrades to the fallback icon
        // instead of a broken image.
        return Image.file(
          File(media.path),
          key: const Key('avatar-media-image'),
          width: _size,
          height: _size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _fallbackIcon(context),
        );
      case AvatarMediaKind.video:
        return _AvatarVideo(
          key: const Key('avatar-media-video'),
          path: media.path,
          size: _size,
          fallback: _fallbackIcon(context),
        );
    }
  }

  Widget _fallbackIcon(BuildContext context) {
    return Container(
      key: const Key('avatar-fallback-icon'),
      width: _size,
      height: _size,
      color: context.zSurface,
      alignment: Alignment.center,
      child: Icon(
        avatarFallbackIcon(widget.action),
        size: 34,
        color: context.zMuted,
      ),
    );
  }
}

/// Looping, muted video inside the circle. Instantiated ONLY for stored
/// video media (never in tests, never on the settings screen); every
/// lifecycle failure — missing file, unsupported codec, dead platform —
/// degrades to the fallback icon, never to an error UI.
class _AvatarVideo extends StatefulWidget {
  const _AvatarVideo({
    super.key,
    required this.path,
    required this.size,
    required this.fallback,
  });

  final String path;
  final double size;
  final Widget fallback;

  @override
  State<_AvatarVideo> createState() => _AvatarVideoState();
}

class _AvatarVideoState extends State<_AvatarVideo> {
  VideoPlayerController? _controller;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didUpdateWidget(_AvatarVideo old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) {
      _disposeController();
      _ready = false;
      _init();
    }
  }

  @override
  void dispose() {
    _disposeController();
    super.dispose();
  }

  Future<void> _init() async {
    final VideoPlayerController controller = VideoPlayerController.file(
      File(widget.path),
    );
    _controller = controller;
    try {
      await controller.initialize();
      if (!mounted || !identical(controller, _controller)) {
        // The widget went away (or moved to another file) while the
        // platform was opening this one.
        await controller.dispose();
        return;
      }
      await controller.setLooping(true);
      await controller.setVolume(0);
      await controller.play();
      if (!mounted) return;
      setState(() => _ready = true);
    } catch (_) {
      if (identical(controller, _controller)) {
        _controller = null;
        try {
          await controller.dispose();
        } catch (_) {}
      }
      if (mounted) setState(() => _ready = false);
    }
  }

  void _disposeController() {
    final VideoPlayerController? controller = _controller;
    _controller = null;
    if (controller == null) return;
    // Fire-and-forget by design: dispose is an async platform call and
    // this runs from dispose()/didUpdateWidget which cannot await.
    controller.dispose().catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    final VideoPlayerController? controller = _controller;
    if (!_ready || controller == null || !controller.value.isInitialized) {
      return widget.fallback;
    }
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: controller.value.size.width,
          height: controller.value.size.height,
          child: VideoPlayer(controller),
        ),
      ),
    );
  }
}
