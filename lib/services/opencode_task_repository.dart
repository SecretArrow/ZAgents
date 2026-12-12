import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'opencode_task_model.dart';

/// Local persistence for OpenCode Serve EXECUTION tasks — v1.57.0.
///
/// The runner creates one repository at boot and saves every
/// [OpenCodeTaskRecord] it drives, row by row, so the tasks screen can
/// list history, replay journals and resume runs after a restart. The
/// execution itself happens on the SERVER — this repository only
/// remembers what happened, it never re-drives it.
///
/// Persistence contract (same shape as the session/cron/settings prefs
/// repositories): everything lives under [kPrefsKey] as one JSON object
/// `{"<taskId>": <record.toJson()>}`. Corrupt JSON or a non-map payload
/// degrades to an empty repository at [create]; a row that is not a
/// map, or whose id/objective/conversationKey decodes empty, is
/// skipped while the readable rows survive; write failures inside the
/// private persist step are swallowed — storage must never crash boot,
/// the tasks screen or an ongoing run.
class OpenCodeTaskRepository {
  OpenCodeTaskRepository._(
    this._prefs,
    Map<String, OpenCodeTaskRecord> loaded,
  ) : _tasks = loaded;

  final SharedPreferences _prefs;

  /// In-memory copy of the persisted map; authoritative between
  /// persists.
  final Map<String, OpenCodeTaskRecord> _tasks;

  /// Prefs key holding the whole repository as one JSON object.
  static const String kPrefsKey = 'zagents.opencode.tasks.v1';

  /// The single journal line [markInterruptedAtBoot] appends: it tells
  /// the user why the task is resumable instead of running, and that
  /// nothing will be re-run without an explicit decision.
  static const String _kBootInterruptMessage =
      'app restarted mid-run — resume manually';

  /// Builds the repository: `SharedPreferences.getInstance()` followed
  /// by a defensive decode of everything stored under [kPrefsKey]
  /// (see the class doc for the failure modes and their fallbacks).
  static Future<OpenCodeTaskRepository> create() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return OpenCodeTaskRepository._(prefs, _decode(prefs));
  }

  /// Every stored task, newest first by createdAt so the tasks screen
  /// renders history top-down without re-sorting; rows without a
  /// createdAt (a hand-mangled store) sort last instead of blowing up
  /// the comparator. Returns a fresh list — a caller shuffling it
  /// cannot corrupt the in-memory store.
  Future<List<OpenCodeTaskRecord>> list() async {
    final List<OpenCodeTaskRecord> rows = _tasks.values.toList();
    rows.sort(_newestFirst);
    return rows;
  }

  /// The task stored under [id], or null when nothing matches. Async
  /// for symmetry with the write APIs; the lookup itself is a plain
  /// in-memory map read.
  Future<OpenCodeTaskRecord?> find(String id) async => _tasks[id];

  /// Upserts [record] as-given under its own id — the CALLER stamps
  /// updatedAt before saving; the repository never mutates records on
  /// their way in. Persists the full snapshot immediately and never
  /// throws (see [_persist] for the degraded-storage contract).
  Future<void> save(OpenCodeTaskRecord record) async {
    _tasks[record.id] = record;
    await _persist();
  }

  /// Drops the task stored under [id] and persists. Removing an absent
  /// id is a no-op — nothing is removed and no write happens.
  Future<void> remove(String id) async {
    if (_tasks.remove(id) == null) return;
    await _persist();
  }

  /// Wipes every stored task and persists the empty map (debug / reset
  /// flows). Server-side effects are the server's own; only the local
  /// rows are forgotten.
  Future<void> clear() async {
    _tasks.clear();
    await _persist();
  }

  /// Boot-time reconciliation, called once right after [create]: every
  /// task still marked running belongs to a run that died with the app
  /// — the server may even still be executing it, invisible to the
  /// user. Auto-resuming would duplicate non-idempotent server-side
  /// work (the anti-duplicate-execution rule), so each such row only
  /// flips to [OpenCodeTaskStatus.interrupted] with one info journal
  /// line ([_kBootInterruptMessage]) and the user decides whether to
  /// resume. Rows in every other status — pending, awaiting approval
  /// or terminal — are left untouched, and nothing is restarted.
  Future<void> markInterruptedAtBoot() async {
    bool changed = false;
    for (final MapEntry<String, OpenCodeTaskRecord> row
        in _tasks.entries.toList()) {
      if (row.value.status != OpenCodeTaskStatus.running) continue;
      _tasks[row.key] = row.value
          .copyWith(status: OpenCodeTaskStatus.interrupted)
          .withLog(
            OpenCodeTaskLogEntry(
              level: OpenCodeTaskLogLevel.info,
              message: _kBootInterruptMessage,
              at: DateTime.now(),
            ),
          );
      changed = true;
    }
    if (!changed) return;
    await _persist();
  }

  /// Newest-first comparator: descending createdAt, nulls last so a
  /// mangled row cannot crash the sort.
  static int _newestFirst(OpenCodeTaskRecord a, OpenCodeTaskRecord b) {
    final DateTime? aCreatedAt = a.createdAt;
    final DateTime? bCreatedAt = b.createdAt;
    if (aCreatedAt == null && bCreatedAt == null) return 0;
    if (aCreatedAt == null) return 1;
    if (bCreatedAt == null) return -1;
    return bCreatedAt.compareTo(aCreatedAt);
  }

  /// Writes the whole map as one JSON snapshot. Storage failures are
  /// swallowed on purpose: a failing prefs backend must never crash a
  /// run or the tasks screen — the in-memory map stays authoritative
  /// for the rest of the run and the next save retries the full
  /// snapshot.
  Future<void> _persist() async {
    try {
      await _prefs.setString(
        kPrefsKey,
        jsonEncode(<String, dynamic>{
          for (final MapEntry<String, OpenCodeTaskRecord> row
              in _tasks.entries)
            row.key: row.value.toJson(),
        }),
      );
    } catch (_) {
      // Degraded persistence: tasks keep running on the in-memory map.
    }
  }

  /// Decodes the stored JSON map into the in-memory map, skipping the
  /// unreadable rows instead of throwing (never crash boot — same
  /// trade-off as the other prefs repositories). Rows are re-keyed by
  /// their own decoded id so find/save/remove agree on the key even
  /// when a mangled store has the slot key out of sync.
  static Map<String, OpenCodeTaskRecord> _decode(SharedPreferences prefs) {
    final String? raw = prefs.getString(kPrefsKey);
    if (raw == null || raw.isEmpty) {
      return <String, OpenCodeTaskRecord>{};
    }
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return <String, OpenCodeTaskRecord>{};
      }
      final Map<String, OpenCodeTaskRecord> tasks =
          <String, OpenCodeTaskRecord>{};
      for (final MapEntry<dynamic, dynamic> row in decoded.entries) {
        if (row.key is! String) continue;
        final dynamic value = row.value;
        if (value is! Map<String, dynamic>) continue;
        final OpenCodeTaskRecord record = OpenCodeTaskRecord.fromJson(value);
        if (record.id.isEmpty ||
            record.objective.isEmpty ||
            record.conversationKey.isEmpty) {
          continue;
        }
        tasks[record.id] = record;
      }
      return tasks;
    } catch (_) {
      // Corrupted store: degrade to empty rather than crash boot.
      return <String, OpenCodeTaskRecord>{};
    }
  }
}
