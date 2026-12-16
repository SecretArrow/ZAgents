/// v1.67.0 — the service-layer seam between the agent tool surface
/// (`cron_list` / `cron_create` / `cron_toggle` / `cron_delete` /
/// `cron_run_now`) and the app's persisted cron store, exactly like the
/// live-browser bridge does for the live browser.
///
/// Pure Dart on purpose (no Flutter, no Riverpod, no di.dart import) so
/// [ToolExecutor] can depend on it without dragging the UI graph into the
/// service layer — and so tests can script it with a trivial fake. di.dart
/// wires the real implementation against the CronJobsController; the
/// executor treats a null bridge as "scheduled tasks unavailable in this
/// build".
///
/// Session separation is part of the contract: the chat action of a job
/// created by the AI defaults to the CALLING chat session ([sessionId] of
/// [create]), so cron answers land in exactly that conversation — jobs
/// never mix one chat's history into another. A spec that explicitly asks
/// for a new chat per fire (`chatSessionId: ''`) gets a fresh background
/// chat on every fire instead.
library;

/// The operations the agent's scheduled-task tools need, as plain function
/// seams so [ToolExecutor] stays free of Riverpod.
class CronControlBridge {
  const CronControlBridge({
    required this.list,
    required this.create,
    required this.toggle,
    required this.setMaster,
    required this.remove,
    required this.runNow,
  });

  /// Model-facing overview of the scheduled-task store: the master switch,
  /// the standby state and every job row (id, name, expression, action,
  /// enabled, next/last run, last result).
  final Future<Map<String, dynamic>> Function() list;

  /// Creates (or replaces by name) ONE job. [spec] carries the normalized
  /// tool arguments — `name`, `expression`, `action`
  /// ('chat' | 'notification' | 'agent'), `prompt`, `chatSessionId`
  /// (null = the calling chat, '' = a new chat per fire), `notifTitle`,
  /// `notifText`, `enabled` — and [sessionId] is the CALLING chat, the
  /// default fire target of the chat action. Returns the job row (or an
  /// `{'ok': false, 'error': …}` refusal — never throws).
  final Future<Map<String, dynamic>> Function(
    Map<String, dynamic> spec,
    String? sessionId,
  )
  create;

  /// Enables/disables ONE job, resolved by id or by unique name.
  final Future<Map<String, dynamic>> Function(String idOrName, bool enabled)
  toggle;

  /// Pauses/resumes EVERY job at once (the manager's master switch).
  final Future<Map<String, dynamic>> Function(bool enabled) setMaster;

  /// Deletes ONE job by id or unique name.
  final Future<Map<String, dynamic>> Function(String idOrName) remove;

  /// Fires ONE job immediately (the "Run now" probe of the manager
  /// screen); bookkeeping is recorded like a scheduled fire and the next
  /// occurrence stays anchored.
  final Future<Map<String, dynamic>> Function(String idOrName) runNow;
}
