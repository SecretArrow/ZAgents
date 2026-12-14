import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// One remembered OpenCode Serve session — the registry row, v1.56.0.
///
/// Immutable and const-constructible: the OpenCode transport creates one
/// when the server answers a session create, and re-reads the
/// provider/model pair only as bookkeeping to keep its config in sync.
///
/// v1.65.0 adds [controlMode] — the name of the OpenCode control mode
/// the session was created under ('fullControl' | 'aiOnly'), so a later
/// mode flip detects the stale binding and re-binds to a fresh session
/// instead of reusing one that runs the wrong permission ruleset.
class OpenCodeSessionEntry {
  const OpenCodeSessionEntry({
    required this.sessionId,
    this.providerId,
    this.modelId,
    this.controlMode,
  });

  /// Server-side session id — the only required field.
  final String sessionId;

  /// Provider the session was created with; null when unknown.
  final String? providerId;

  /// Model the session was created with; null when unknown.
  final String? modelId;

  /// v1.65.0 — the control mode the session was created under; null for
  /// legacy rows (pre-v1.65.0), which the transport reads as fullControl
  /// (those sessions were created without any ruleset).
  final String? controlMode;

  /// Serializable form; optional fields are omitted when null so rows stay
  /// small and older payloads decode back with the optionals at null.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'sessionId': sessionId,
    if (providerId != null) 'providerId': providerId,
    if (modelId != null) 'modelId': modelId,
    if (controlMode != null) 'controlMode': controlMode,
  };

  /// Tolerant decoder: unknown keys are ignored; missing or non-string
  /// optional fields decode to null; a missing/corrupt sessionId degrades
  /// to the empty-string default instead of throwing — a damaged row must
  /// never take the chat down with it.
  factory OpenCodeSessionEntry.fromJson(Map<String, dynamic> json) =>
      OpenCodeSessionEntry(
        sessionId: _readString(json['sessionId']) ?? '',
        providerId: _readString(json['providerId']),
        modelId: _readString(json['modelId']),
        controlMode: _readString(json['controlMode']),
      );

  static String? _readString(dynamic value) => value is String ? value : null;
}

/// Maps a stable app conversation key to its OpenCode Serve session —
/// v1.56.0.
///
/// Official-client parity: a chat whose `LlmConfig.conversationKey` is
/// non-null reuses ONE persistent server-side session instead of
/// flattening history into every turn, so the OpenCode server keeps the
/// conversation context across turns. This registry is the persistence
/// layer for that binding: the sessions themselves live on the SERVER
/// (its own storage) — the registry only remembers the id, letting the
/// binding survive app restarts.
///
/// A 404 on a remembered id means the server lost the session (fresh
/// server, wiped storage) — the transport then creates a new one and
/// re-saves it under the same conversation key via [save].
///
/// Persistence contract (same shape as the cron/settings/local-ai prefs
/// repositories): everything lives under [kPrefsKey] as one JSON object
/// `{"<conversationKey>": <entry>}`. Corrupt JSON or a non-map payload
/// degrades to an empty registry at [create]; a non-string key, a
/// non-map entry value or an entry without a usable sessionId skips
/// just that row; write failures inside the private persist step are
/// swallowed — storage must never crash an ongoing chat.
class OpenCodeSessionRegistry {
  OpenCodeSessionRegistry._(
    this._prefs,
    Map<String, OpenCodeSessionEntry> loaded,
  ) : _sessions = loaded;

  final SharedPreferences _prefs;

  /// In-memory copy of the persisted map; authoritative between persists.
  final Map<String, OpenCodeSessionEntry> _sessions;

  /// Prefs key holding the whole registry as one JSON object.
  static const String kPrefsKey = 'zagents.opencode.sessions.v1';

  /// Builds the registry: `SharedPreferences.getInstance()` followed by a
  /// defensive decode of everything stored under [kPrefsKey] (see the
  /// class doc for the failure modes and their fallbacks).
  static Future<OpenCodeSessionRegistry> create() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return OpenCodeSessionRegistry._(prefs, _decode(prefs));
  }

  /// Current entry for [conversationKey], or null when the conversation
  /// has no remembered session yet — the first turn, or after the server
  /// lost it; the transport then creates one and saves it here.
  ///
  /// Async for symmetry with the write APIs; the lookup itself is a plain
  /// in-memory map read.
  Future<OpenCodeSessionEntry?> find(String conversationKey) async =>
      _sessions[conversationKey];

  /// Remembers [entry] as the session for [conversationKey], overwriting
  /// any previous row (a 404-recreate re-binds the same conversation to
  /// its new session id). Persists the full snapshot immediately.
  Future<void> save(String conversationKey, OpenCodeSessionEntry entry) async {
    _sessions[conversationKey] = entry;
    await _persist();
  }

  /// Drops the remembered session for [conversationKey] and persists.
  /// Forgetting an absent key is a no-op — nothing is removed and no
  /// write happens.
  Future<void> forget(String conversationKey) async {
    if (_sessions.remove(conversationKey) == null) return;
    await _persist();
  }

  /// Wipes every remembered binding and persists the empty map (debug /
  /// reset flows). The server keeps its own sessions; only the local
  /// bindings are forgotten.
  Future<void> clear() async {
    _sessions.clear();
    await _persist();
  }

  /// Writes the whole map as one JSON snapshot. Storage failures are
  /// swallowed on purpose: a failing prefs backend must never crash an
  /// ongoing chat — the in-memory map stays authoritative for the rest
  /// of the run and the next save retries the full snapshot.
  Future<void> _persist() async {
    try {
      await _prefs.setString(
        kPrefsKey,
        jsonEncode(<String, dynamic>{
          for (final MapEntry<String, OpenCodeSessionEntry> row
              in _sessions.entries)
            row.key: row.value.toJson(),
        }),
      );
    } catch (_) {
      // Degraded persistence: chat keeps running on the in-memory map.
    }
  }

  /// Decodes the stored JSON map into the in-memory map, skipping the
  /// unreadable pieces instead of throwing (never crash boot — same
  /// trade-off as the other prefs repositories).
  static Map<String, OpenCodeSessionEntry> _decode(SharedPreferences prefs) {
    final String? raw = prefs.getString(kPrefsKey);
    if (raw == null || raw.isEmpty) {
      return <String, OpenCodeSessionEntry>{};
    }
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return <String, OpenCodeSessionEntry>{};
      }
      final Map<String, OpenCodeSessionEntry> sessions =
          <String, OpenCodeSessionEntry>{};
      for (final MapEntry<dynamic, dynamic> row in decoded.entries) {
        if (row.key is! String) continue;
        final dynamic value = row.value;
        if (value is! Map<String, dynamic>) continue;
        final OpenCodeSessionEntry entry = OpenCodeSessionEntry.fromJson(value);
        if (entry.sessionId.isEmpty) continue;
        sessions[row.key as String] = entry;
      }
      return sessions;
    } catch (_) {
      // Corrupted store: degrade to empty rather than crash boot.
      return <String, OpenCodeSessionEntry>{};
    }
  }
}
