import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../di.dart';
import '../models/avatar.dart';

/// Abstraction over the persistent avatar store (master switch,
/// remembered position, per-action media paths). [load] is synchronous
/// on purpose — it mirrors the [PrefsSettingsRepository] /
/// [PrefsCronRepository] contract so the Riverpod controller can build
/// its state without awaiting platform channels.
abstract class AvatarRepository {
  AvatarSettings load();
  Future<void> save(AvatarSettings state);
}

/// Production [AvatarRepository] backed by SharedPreferences under
/// `zagents.avatar.v1`. Corrupted JSON degrades to the defaults rather
/// than crashing boot (same trade-off as the settings and cron stores).
class PrefsAvatarRepository implements AvatarRepository {
  PrefsAvatarRepository(this._prefs);

  final SharedPreferences _prefs;

  static const String _key = 'zagents.avatar.v1';

  static Future<PrefsAvatarRepository> create() async =>
      PrefsAvatarRepository(await SharedPreferences.getInstance());

  @override
  AvatarSettings load() {
    final String? raw = _prefs.getString(_key);
    if (raw == null || raw.isEmpty) return AvatarSettings();
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return AvatarSettings();
      return AvatarSettings.fromJson(decoded);
    } catch (_) {
      // Corrupted store: fall back to defaults rather than crash boot.
      return AvatarSettings();
    }
  }

  @override
  Future<void> save(AvatarSettings state) async {
    await _prefs.setString(_key, jsonEncode(state.toJson()));
  }
}

/// In-memory repository for unit and widget tests.
class MemoryAvatarRepository implements AvatarRepository {
  MemoryAvatarRepository([AvatarSettings? initial])
    : _state = initial ?? AvatarSettings();

  AvatarSettings _state;

  /// Number of [save] calls — lets tests assert the overlay persisted
  /// a drag exactly once (no save storms per pointer move).
  int saveCalls = 0;

  @override
  AvatarSettings load() => _state;

  @override
  Future<void> save(AvatarSettings state) async {
    saveCalls++;
    _state = state;
  }
}

/// Riverpod controller for [AvatarSettings] — the same
/// immediate-persistence shape as [SettingsController] and
/// [CronJobsController]: state is applied in-session first, the repo
/// write follows, and a failed write degrades silently (the toggle /
/// drag still works for this session).
class AvatarController extends Notifier<AvatarSettings> {
  @override
  AvatarSettings build() => ref.watch(avatarRepositoryProvider).load();

  AvatarRepository get _repo => ref.read(avatarRepositoryProvider);

  Future<void> _persist(AvatarSettings next) async {
    state = next;
    try {
      await _repo.save(next);
    } catch (_) {
      // Degraded persistence: in-session state stays applied.
    }
  }

  /// Master show/hide switch (Settings tile and the bubble's own
  /// "hide" menu action).
  Future<void> setEnabled(bool enabled) async =>
      _persist(state.copyWith(enabled: enabled));

  /// Persists the bubble's drag position as overlay fractions. Values
  /// are clamped defensively — the overlay clamps again at render time,
  /// so the stored value is only an anchor, never a layout crash.
  Future<void> setPosition(double posX, double posY) async => _persist(
    state.copyWith(posX: clampFraction(posX), posY: clampFraction(posY)),
  );

  /// Restores the default anchor (Settings → reset position).
  Future<void> resetPosition() async => _persist(
    state.copyWith(
      posX: AvatarSettings.defaultPosX,
      posY: AvatarSettings.defaultPosY,
    ),
  );

  /// Stores [media] for [action] after a successful capture/import.
  Future<void> setMedia(AvatarAction action, AvatarMedia media) async =>
      _persist(
        state.copyWith(
          media: <AvatarAction, AvatarMedia>{...state.media, action: media},
        ),
      );

  /// Drops [action]'s media entry — the bubble falls back to its
  /// themed icon for that activity.
  Future<void> clearMedia(AvatarAction action) async {
    final Map<AvatarAction, AvatarMedia> next = <AvatarAction, AvatarMedia>{
      ...state.media,
    }..remove(action);
    await _persist(state.copyWith(media: next));
  }
}
