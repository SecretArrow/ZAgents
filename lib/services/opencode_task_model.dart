/// v1.57.0 — shared data model for OpenCode Serve EXECUTION tasks.
///
/// This file is the CONTRACT every execution-mode component codes against:
/// the task runner, the task repository, the approval detector, the VM
/// client and the tasks screen all speak these types. Keep it dependency
/// free (pure Dart, no imports) so every layer can use it.
///
/// Semantics (v1.57.0 design):
/// - A task is ONE objective delegated to the connected `opencode serve`
///   instance, executed multi-step inside ITS environment (the server's
///   working directory / VM): the runner prompts the session, the OpenCode
///   agent plans, calls its tools (bash, file edits, ...) server-side, and
///   the runner observes the live tool events, iteration after iteration,
///   until the objective is verified achieved, genuinely blocked, or needs
///   the user's approval for a consequential action.
/// - NOTHING here simulates execution: every status transition is driven by
///   real HTTP responses or SSE events from the server.

/// Lifecycle of an execution task.
enum OpenCodeTaskStatus {
  /// Created, never started yet.
  pending,

  /// Runner is prompting the server session right now.
  running,

  /// The agent proposed a consequential action and is WAITING for the
  /// user's approve/deny decision — see [OpenCodeApprovalRequest].
  awaitingApproval,

  /// The agent verified the objective achieved (ZAGENTS-COMPLETE marker).
  completed,

  /// A genuine blocker was reported (ZAGENTS-BLOCKED marker, or the step
  /// budget ran out without either marker).
  blocked,

  /// The run failed with an unrecoverable error.
  failed,

  /// The user stopped the run (interrupt sent to the server).
  aborted,

  /// The app died / restarted mid-run. NEVER auto-restarted: the task
  /// stays resumable-on-demand to avoid duplicating non-idempotent work.
  interrupted,
}

/// Tolerant status decode — unknown wire names degrade to [pending], a
/// corrupt store must never take the tasks screen down with it.
OpenCodeTaskStatus openCodeTaskStatusFromName(String? name) {
  for (final OpenCodeTaskStatus s in OpenCodeTaskStatus.values) {
    if (s.name == name) return s;
  }
  return OpenCodeTaskStatus.pending;
}

extension OpenCodeTaskStatusX on OpenCodeTaskStatus {
  /// The run is over for good (no resume possible).
  bool get isTerminal => switch (this) {
        OpenCodeTaskStatus.completed ||
        OpenCodeTaskStatus.blocked ||
        OpenCodeTaskStatus.failed ||
        OpenCodeTaskStatus.aborted => true,
        _ => false,
      };

  /// A start/continue call makes sense for this status.
  bool get isResumable => !isTerminal;
}

/// One observed tool execution inside the server VM, surfaced from the
/// `session.tool.*` SSE events (v1.57.0). [state] mirrors the event kind:
/// started (input.started), success (success), failed (failed).
class OpenCodeToolActivity {
  const OpenCodeToolActivity({
    required this.tool,
    required this.state,
    this.detail,
    this.at,
  });

  /// Tool name exactly as the server reports it (bash, read, edit, ...).
  final String tool;

  /// 'started' | 'success' | 'failed'.
  final String state;

  /// Short human summary — first text part of the tool output, or the
  /// error message for failures. Null when nothing useful was attached.
  final String? detail;

  /// When the activity was observed locally (client clock).
  final DateTime? at;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'tool': tool,
        'state': state,
        if (detail != null) 'detail': detail,
        if (at != null) 'at': at!.toIso8601String(),
      };

  factory OpenCodeToolActivity.fromJson(Map<String, dynamic> json) =>
      OpenCodeToolActivity(
        tool: _readString(json['tool']) ?? '',
        state: _readString(json['state']) ?? 'started',
        detail: _readString(json['detail']),
        at: _readDate(json['at']),
      );
}

/// Log line level for the task execution journal.
enum OpenCodeTaskLogLevel { info, tool, error, approval }

OpenCodeTaskLogLevel _levelFromName(String? name) {
  for (final OpenCodeTaskLogLevel l in OpenCodeTaskLogLevel.values) {
    if (l.name == name) return l;
  }
  return OpenCodeTaskLogLevel.info;
}

/// One line of the execution journal — persisted with the task so the
/// tasks screen can replay what actually happened after a restart.
class OpenCodeTaskLogEntry {
  const OpenCodeTaskLogEntry({
    required this.level,
    required this.message,
    this.at,
  });

  final OpenCodeTaskLogLevel level;
  final String message;
  final DateTime? at;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'level': level.name,
        'message': message,
        if (at != null) 'at': at!.toIso8601String(),
      };

  factory OpenCodeTaskLogEntry.fromJson(Map<String, dynamic> json) =>
      OpenCodeTaskLogEntry(
        level: _levelFromName(_readString(json['level'])),
        message: _readString(json['message']) ?? '',
        at: _readDate(json['at']),
      );
}

/// A consequential action the agent proposed and MUST NOT perform before
/// the user decides. Parsed from the agent's `ZAGENTS-APPROVAL:` line —
/// enforcement is cooperative (the protocol forbids the agent from
/// running the action before the marker; the runner additionally never
/// auto-answers), and this is documented as such in the README.
class OpenCodeApprovalRequest {
  const OpenCodeApprovalRequest({
    required this.action,
    required this.consequences,
  });

  /// The proposed action, one terse line ("send email to X about Y").
  final String action;

  /// What happens if it is approved — the consequences the agent stated.
  final String consequences;

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'action': action, 'consequences': consequences};

  factory OpenCodeApprovalRequest.fromJson(Map<String, dynamic> json) =>
      OpenCodeApprovalRequest(
        action: _readString(json['action']) ?? '',
        consequences: _readString(json['consequences']) ?? '',
      );
}

/// Final outcome of one runner execution — what the caller reports to UI.
class OpenCodeTaskResult {
  const OpenCodeTaskResult({
    required this.status,
    required this.summary,
    required this.turns,
    this.artifacts = const <String>[],
    this.error,
    this.lastTurnContent = '',
  });

  final OpenCodeTaskStatus status;

  /// The agent's own verified summary (completed) or blocker reason.
  final String summary;

  /// How many server turns the objective actually took.
  final int turns;

  /// Server-side file paths the run touched/created (best effort).
  final List<String> artifacts;

  /// Error text when status is [OpenCodeTaskStatus.failed].
  final String? error;

  /// FULL text of the final server turn — the chat surface renders this
  /// (the marker payload alone would be too terse for a chat message).
  final String lastTurnContent;
}

/// Cap of retained log entries per task — a ring journal, the earliest
/// lines drop off so a chatty task cannot grow prefs without bound.
const int kOpenCodeTaskLogCap = 200;

/// The persisted task record — one row of the task repository.
class OpenCodeTaskRecord {
  const OpenCodeTaskRecord({
    required this.id,
    required this.objective,
    required this.conversationKey,
    this.sessionId,
    this.status = OpenCodeTaskStatus.pending,
    this.maxSteps = 8,
    this.completedSteps = 0,
    this.logs = const <OpenCodeTaskLogEntry>[],
    this.artifacts = const <String>[],
    this.approval,
    this.providerId,
    this.modelId,
    this.error,
    this.createdAt,
    this.updatedAt,
    this.startedAt,
    this.finishedAt,
  });

  /// Stable local id (uuid). Server never sees it.
  final String id;

  /// The user's objective, verbatim.
  final String objective;

  /// Registry key for the server session — 'task-<id>' for screen tasks,
  /// or the chat's sessionId when execution mode runs inside a chat.
  final String conversationKey;

  /// Server session id once created (may be re-bound after a 404 heal).
  final String? sessionId;

  final OpenCodeTaskStatus status;

  /// Step budget — max server turns before the runner reports blocked.
  final int maxSteps;

  /// Turns already completed (checkpoint for resume bookkeeping).
  final int completedSteps;

  /// Ring journal, newest last, capped at [kOpenCodeTaskLogCap].
  final List<OpenCodeTaskLogEntry> logs;

  /// Server file paths created/modified by the run so far.
  final List<String> artifacts;

  /// The approval the run is paused on, if any.
  final OpenCodeApprovalRequest? approval;

  final String? providerId;
  final String? modelId;

  /// Error text for status failed (also kept on interrupted for context).
  final String? error;

  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? startedAt;
  final DateTime? finishedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'objective': objective,
        'conversationKey': conversationKey,
        if (sessionId != null) 'sessionId': sessionId,
        'status': status.name,
        'maxSteps': maxSteps,
        'completedSteps': completedSteps,
        'logs': <Map<String, dynamic>>[
          for (final OpenCodeTaskLogEntry l in logs) l.toJson(),
        ],
        'artifacts': artifacts,
        if (approval != null) 'approval': approval!.toJson(),
        if (providerId != null) 'providerId': providerId,
        if (modelId != null) 'modelId': modelId,
        if (error != null) 'error': error,
        if (createdAt != null) 'createdAt': createdAt!.toIso8601String(),
        if (updatedAt != null) 'updatedAt': updatedAt!.toIso8601String(),
        if (startedAt != null) 'startedAt': startedAt!.toIso8601String(),
        if (finishedAt != null) 'finishedAt': finishedAt!.toIso8601String(),
      };

  /// Tolerant decode: a damaged row degrades field-by-field instead of
  /// throwing; a missing id/objective/conversationKey yields the empty
  /// string and the repository SKIPS such rows.
  factory OpenCodeTaskRecord.fromJson(Map<String, dynamic> json) =>
      OpenCodeTaskRecord(
        id: _readString(json['id']) ?? '',
        objective: _readString(json['objective']) ?? '',
        conversationKey: _readString(json['conversationKey']) ?? '',
        sessionId: _readString(json['sessionId']),
        status: openCodeTaskStatusFromName(_readString(json['status'])),
        maxSteps: _readInt(json['maxSteps']) ?? 8,
        completedSteps: _readInt(json['completedSteps']) ?? 0,
        logs: _readList(json['logs'])
            .map(OpenCodeTaskLogEntry.fromJson)
            .toList(growable: false),
        artifacts: <String>[
          for (final dynamic a in _readList(json['artifacts']))
            if (a is String && a.isNotEmpty) a,
        ],
        approval: json['approval'] is Map<String, dynamic>
            ? OpenCodeApprovalRequest.fromJson(
                json['approval'] as Map<String, dynamic>,
              )
            : null,
        providerId: _readString(json['providerId']),
        modelId: _readString(json['modelId']),
        error: _readString(json['error']),
        createdAt: _readDate(json['createdAt']),
        updatedAt: _readDate(json['updatedAt']),
        startedAt: _readDate(json['startedAt']),
        finishedAt: _readDate(json['finishedAt']),
      );

  /// Appends a log line (cap applied) — returns a NEW record.
  OpenCodeTaskRecord withLog(OpenCodeTaskLogEntry entry) {
    final List<OpenCodeTaskLogEntry> kept =
        logs.length >= kOpenCodeTaskLogCap
            ? logs.sublist(logs.length - kOpenCodeTaskLogCap + 1)
            : logs;
    return _scoped(
      logs: <OpenCodeTaskLogEntry>[...kept, entry],
    );
  }

  /// Merges new artifact paths (de-duplicated, order preserved).
  OpenCodeTaskRecord withArtifacts(List<String> paths) {
    final List<String> merged = <String>[...artifacts];
    for (final String p in paths) {
      if (p.isNotEmpty && !merged.contains(p)) merged.add(p);
    }
    return _scoped(artifacts: merged);
  }

  OpenCodeTaskRecord withApproval(OpenCodeApprovalRequest request) =>
      _scoped(approval: request, status: OpenCodeTaskStatus.awaitingApproval);

  /// Drops a decided approval (status moves on via a later copy).
  OpenCodeTaskRecord clearApproval() =>
      _scoped(approval: null, useClearApproval: true);

  /// Non-null field copy. Nullables only change through the named
  /// helpers above, so no sentinel gymnastics is needed here.
  OpenCodeTaskRecord copyWith({
    String? sessionId,
    OpenCodeTaskStatus? status,
    int? maxSteps,
    int? completedSteps,
    String? providerId,
    String? modelId,
    String? error,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? startedAt,
    DateTime? finishedAt,
    String? objective,
  }) =>
      _scoped(
        sessionId: sessionId,
        status: status,
        maxSteps: maxSteps,
        completedSteps: completedSteps,
        providerId: providerId,
        modelId: modelId,
        error: error,
        createdAt: createdAt,
        updatedAt: updatedAt,
        startedAt: startedAt,
        finishedAt: finishedAt,
        objective: objective,
      );

  // The single rebuild point — every helper above funnels here.
  OpenCodeTaskRecord _scoped({
    List<OpenCodeTaskLogEntry>? logs,
    List<String>? artifacts,
    Object? approval,
    bool useClearApproval = false,
    String? sessionId,
    OpenCodeTaskStatus? status,
    int? maxSteps,
    int? completedSteps,
    String? providerId,
    String? modelId,
    String? error,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? startedAt,
    DateTime? finishedAt,
    String? objective,
  }) =>
      OpenCodeTaskRecord(
        id: id,
        objective: objective ?? this.objective,
        conversationKey: conversationKey,
        sessionId: sessionId ?? this.sessionId,
        status: status ?? this.status,
        maxSteps: maxSteps ?? this.maxSteps,
        completedSteps: completedSteps ?? this.completedSteps,
        logs: logs ?? this.logs,
        artifacts: artifacts ?? this.artifacts,
        approval: useClearApproval
            ? null
            : (approval is OpenCodeApprovalRequest
                ? approval as OpenCodeApprovalRequest
                : this.approval),
        providerId: providerId ?? this.providerId,
        modelId: modelId ?? this.modelId,
        error: error ?? this.error,
        createdAt: createdAt ?? this.createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        startedAt: startedAt ?? this.startedAt,
        finishedAt: finishedAt ?? this.finishedAt,
      );
}

String? _readString(dynamic value) => value is String ? value : null;

int? _readInt(dynamic value) =>
    value is int ? value : (value is num ? value.toInt() : null);

List<Map<String, dynamic>> _readList(dynamic value) {
  if (value is! List) return const <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final dynamic e in value)
      if (e is Map<String, dynamic>) e,
  ];
}

DateTime? _readDate(dynamic value) =>
    value is String ? DateTime.tryParse(value) : null;
