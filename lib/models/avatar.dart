// v1.61.0 — floating avatar companion: model definitions.
//
// The avatar is a small draggable bubble that floats above the chat
// shell. It mirrors the app's CURRENT activity and each activity
// renders its OWN media — a static photo, an animated GIF/WebP or a
// looping muted video — captured with the camera or picked from local
// files. Everything the bubble needs to survive a restart lives in
// [AvatarSettings]: the master show/hide switch, the per-action media
// paths and the remembered drag position. Persistence is owned by the
// avatar repository (services/avatar_repository.dart), mirroring the
// cron-store contract (synchronous load + async save).
//
// Deliberately free of imports: the state derivation takes plain
// booleans so the model (and its unit tests) never need the voice or
// chat services. The UI layer maps its live providers onto
// [deriveAvatarAction].

/// What the companion is doing right now. The order is the priority:
/// a live voice call wins over a running agent task (the call is the
/// dominant mode — its thinking phase is its own visual), which wins
/// over the relaxed default.
enum AvatarAction {
  /// Nothing is happening — the relaxed default ("santai").
  idle,

  /// An agent task or plain chat turn is streaming in the open chat.
  working,

  /// A live voice call is processing the heard utterance (the gap
  /// between hearing the user and voicing the reply).
  thinking,

  /// A voice call is live (connecting, listening to the user, or
  /// speaking the reply) — "ngobrol".
  chatting;

  /// Stable lowercase name used as the JSON key and widget test key
  /// fragment (`avatar-action-working` etc.).
  String get wireName => switch (this) {
    AvatarAction.idle => 'idle',
    AvatarAction.working => 'working',
    AvatarAction.thinking => 'thinking',
    AvatarAction.chatting => 'chatting',
  };

  /// Inverse of [wireName]; null for unknown values (callers drop the
  /// entry instead of guessing — a typo in stored JSON never remaps a
  /// user's media onto the wrong activity).
  static AvatarAction? fromWireName(String? name) => switch (name) {
    'idle' => AvatarAction.idle,
    'working' => AvatarAction.working,
    'thinking' => AvatarAction.thinking,
    'chatting' => AvatarAction.chatting,
    _ => null,
  };
}

/// How a per-action media file renders inside the bubble. The user
/// never picks the kind explicitly — it is resolved from the source:
/// camera photos and gallery photos are [photo], a picked GIF (or
/// animated WebP) is [animation], and camera/gallery videos are
/// [video].
enum AvatarMediaKind {
  photo,
  animation,
  video;

  String get wireName => switch (this) {
    AvatarMediaKind.photo => 'photo',
    AvatarMediaKind.animation => 'animation',
    AvatarMediaKind.video => 'video',
  };

  static AvatarMediaKind? fromWireName(String? name) => switch (name) {
    'photo' => AvatarMediaKind.photo,
    'animation' => AvatarMediaKind.animation,
    'video' => AvatarMediaKind.video,
    _ => null,
  };
}

/// One stored media file for one [AvatarAction]. [path] is an absolute
/// path inside the app-private `<documents>/avatar/` directory (see
/// AvatarMediaService), so it stays readable across restarts and never
/// leaks between users of a shared device.
class AvatarMedia {
  const AvatarMedia({required this.kind, required this.path});

  final AvatarMediaKind kind;
  final String path;

  bool get hasFile => path.isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': kind.wireName,
    'path': path,
  };

  /// Null on unknown [kind] or empty path — stored entries that fail
  /// this are dropped on load.
  static AvatarMedia? fromJson(Map<String, dynamic> json) {
    final AvatarMediaKind? kind = AvatarMediaKind.fromWireName(
      json['kind'] as String?,
    );
    final String path = json['path'] as String? ?? '';
    if (kind == null || path.isEmpty) return null;
    return AvatarMedia(kind: kind, path: path);
  }

  @override
  bool operator ==(Object other) =>
      other is AvatarMedia && other.kind == kind && other.path == path;

  @override
  int get hashCode => Object.hash(kind, path);
}

/// Persisted state of the floating companion: master switch, remembered
/// position and the per-action media table.
///
/// The position is stored as FRACTIONS (0..1) of the overlay area, not
/// pixels — a rotated screen or a new device resolution re-anchors the
/// bubble at the same relative spot, and rendering clamps it back
/// inside the visible bounds whatever the stored value says.
class AvatarSettings {
  const AvatarSettings({
    this.enabled = true,
    this.posX = defaultPosX,
    this.posY = defaultPosY,
    this.media = const <AvatarAction, AvatarMedia>{},
  });

  /// Default anchor: right edge, slightly below the vertical middle —
  /// deliberately clear of the app bar (top), the composer (bottom) and
  /// the voice-call panel, so the bubble never sits on a tappable
  /// control out of the box.
  static const double defaultPosX = 0.84;
  static const double defaultPosY = 0.52;

  /// Master show/hide switch driven from Settings (and the bubble's
  /// own "hide" menu action). ON by default: the companion ships
  /// visible with themed fallback icons per activity — it is useful
  /// before any media is assigned.
  final bool enabled;

  /// Horizontal fraction of the bubble's CENTER within the overlay.
  final double posX;

  /// Vertical fraction of the bubble's CENTER within the overlay.
  final double posY;

  /// Per-action media; actions without an entry render their fallback
  /// icon. Immutable map — copies are rebuilt wholesale.
  final Map<AvatarAction, AvatarMedia> media;

  AvatarMedia? mediaFor(AvatarAction action) => media[action];

  static const Object _unset = Object();

  AvatarSettings copyWith({
    bool? enabled,
    Object? posX = _unset,
    Object? posY = _unset,
    Map<AvatarAction, AvatarMedia>? media,
  }) => AvatarSettings(
    enabled: enabled ?? this.enabled,
    posX: _fractionOr(posX, this.posX),
    posY: _fractionOr(posY, this.posY),
    media: media ?? this.media,
  );

  /// Object-typed fraction seam (the _unset sentinel distinguishes
  /// "keep" from "set to null"): ints coerce, anything non-numeric
  /// keeps the current value instead of crashing the drag pipeline.
  static double _fractionOr(Object? value, double current) {
    if (value == null || identical(value, _unset)) return current;
    if (value is num) return clampFraction(value.toDouble());
    return current;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'enabled': enabled,
    'posX': posX,
    'posY': posY,
    'media': <String, dynamic>{
      for (final MapEntry<AvatarAction, AvatarMedia> e in media.entries)
        e.key.wireName: e.value.toJson(),
    },
  };

  factory AvatarSettings.fromJson(Map<String, dynamic> json) {
    final Map<AvatarAction, AvatarMedia> media = <AvatarAction, AvatarMedia>{};
    final Map<String, dynamic>? rawMedia = json['media'] is Map<String, dynamic>
        ? json['media'] as Map<String, dynamic>
        : null;
    if (rawMedia != null) {
      for (final MapEntry<String, dynamic> e in rawMedia.entries) {
        final AvatarAction? action = AvatarAction.fromWireName(e.key);
        if (action == null || e.value is! Map<String, dynamic>) continue;
        final AvatarMedia? parsed = AvatarMedia.fromJson(
          e.value as Map<String, dynamic>,
        );
        if (parsed != null) media[action] = parsed;
      }
    }
    return AvatarSettings(
      enabled: json['enabled'] as bool? ?? true,
      posX: clampFraction(_readDouble(json['posX'], defaultPosX)),
      posY: clampFraction(_readDouble(json['posY'], defaultPosY)),
      media: media,
    );
  }

  static double _readDouble(Object? raw, double fallback) {
    if (raw is num) return raw.toDouble();
    return fallback;
  }
}

/// Keeps a stored/rendered fraction inside 0..1 — non-finite and
/// out-of-range values (a corrupted store, a drag that raced a resize)
/// fall back to the nearest valid edge instead of throwing the bubble
/// off screen.
double clampFraction(double value) {
  if (value.isNaN) return 0;
  if (value < 0) return 0;
  if (value > 1) return 1;
  return value;
}

/// Maps the live app state onto the activity the bubble shows.
///
/// Priority (checked top-down):
///  1. A live voice call that is PROCESSING the heard utterance shows
///     [AvatarAction.thinking] — the visible "hold on" beat between
///     hearing the user and voicing the reply.
///  2. Any other live voice-call phase (connecting / listening /
///     speaking) shows [AvatarAction.chatting].
///  3. A running agent task — or any busy chat turn — shows
///     [AvatarAction.working] ("is working", the reference card from
///     the design screenshots).
///  4. Otherwise the relaxed [AvatarAction.idle].
AvatarAction deriveAvatarAction({
  bool chatRunning = false,
  bool voiceCallActive = false,
  bool voiceThinking = false,
}) {
  if (voiceThinking) return AvatarAction.thinking;
  if (voiceCallActive) return AvatarAction.chatting;
  if (chatRunning) return AvatarAction.working;
  return AvatarAction.idle;
}
