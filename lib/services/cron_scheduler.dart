import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../di.dart';
import '../models/cron_job.dart';
import '../models/models.dart' show newId;
import 'background_service.dart';
import 'cron_parser.dart';
import 'cron_repository.dart';
import 'llm_client.dart';
import 'subagents.dart';
import 'telegram_sender.dart';
import 'tool_executor.dart';

/// How often the scheduler checks for due jobs. Cron is minute-granular;
/// 15 s keeps the fire delay invisible while costing one cheap datetime
/// comparison per job per tick.
const Duration cronTickInterval = Duration(seconds: 15);

/// Injectable wall clock — overridable in tests so every cron mutation
/// (save/toggle/reschedule) is deterministic against a fixed instant.
final cronClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Structured outcome of one dispatched action: [ok] feeds the history
/// dot + job status, [detail] is the human-readable line shown in the
/// manager and history list.
class CronDispatchResult {
  const CronDispatchResult({required this.ok, required this.detail});

  final bool ok;
  final String detail;
}

/// Executes one job's action. Implementations never throw — every
/// failure becomes [CronDispatchResult.detail], because a cron fire must
/// never crash the scheduler loop.
abstract class CronActionDispatcher {
  Future<CronDispatchResult> dispatch(CronJob job);
}

/// Production dispatcher: Telegram Bot API, the existing local
/// notification platform channel, and a headless fan-of-subagents agent
/// run (single task, full agent toolset: workspace, web fetch, node,
/// git, private browser context) for the agent action. v1.50.0 adds the
/// chat action: the prompt is injected into a (new or selected) chat
/// session through [runInChat] — the agent answers inside that
/// conversation, visible in the app like any other exchange.
class DefaultCronDispatcher implements CronActionDispatcher {
  DefaultCronDispatcher({
    required this.llm,
    required this.telegram,
    required this.background,
    required this.executeTool,
    required this.resolveConfig,
    this.runInChat,
  });

  final LlmClient llm;
  final TelegramSender telegram;
  final BackgroundRun background;

  /// Tool callback — the shared [ToolExecutor] (see toolExecutorProvider),
  /// so the cron subagent can use the same sandboxed workspace/browser
  /// toolset as in-chat subagents. [sessionId] null = the legacy shared
  /// documents root.
  final Future<ToolResult> Function(
    String name,
    Map<String, dynamic> args, {
    String? sessionId,
    String? browserContext,
  })
  executeTool;
  final LlmConfig Function() resolveConfig;

  /// v1.50.0 — chat action runner: injects the prompt into the session
  /// ([chatSessionId], null = new chat per fire) via
  /// ChatController.sendToSession. Returns null when accepted, otherwise
  /// the English refusal reason recorded in the cron history. Nullable
  /// so tests that never exercise the chat action can omit it.
  final Future<String?> Function(String? sessionId, String prompt)? runInChat;

  static const int _maxNotifChars = 800;

  @override
  Future<CronDispatchResult> dispatch(CronJob job) async {
    switch (job.action) {
      case CronActionKind.telegram:
        final TelegramSendResult result = await telegram.send(
          token: job.telegramToken,
          chatId: job.telegramChatId,
          text: job.messageText,
        );
        return CronDispatchResult(
          ok: result.ok,
          detail: result.ok ? 'sent' : (result.error ?? 'send failed'),
        );

      case CronActionKind.notification:
        final bool ok = await background.notifyDone(
          title: job.notifTitle.trim().isEmpty ? job.name : job.notifTitle,
          text: job.notifText,
        );
        return CronDispatchResult(
          ok: ok,
          detail: ok ? 'notification posted' : 'notification channel failed',
        );

      case CronActionKind.chat:
        if (runInChat == null) {
          return const CronDispatchResult(
            ok: false,
            detail: 'chat runner unavailable',
          );
        }
        final String? refusal = await runInChat!(
          job.chatSessionId.trim().isEmpty ? null : job.chatSessionId.trim(),
          job.agentPrompt,
        );
        return CronDispatchResult(
          ok: refusal == null,
          detail: refusal ?? 'prompt sent to chat',
        );

      case CronActionKind.agent:
        final SubagentRunner runner = SubagentRunner(
          llm: llm,
          resolveConfig: resolveConfig,
          executeTool:
              (
                String name,
                Map<String, dynamic> args,
                String? sessionId, {
                String? browserContext,
              }) => executeTool(
                name,
                args,
                sessionId: sessionId,
                browserContext: browserContext,
              ),
        );
        final List<SubagentOutcome> outcomes = await runner.run(
          <SubagentTaskSpec>[
            SubagentTaskSpec(label: job.name, prompt: job.agentPrompt),
          ],
          // v1.67.0 — the job's OWN workspace, separate from every chat
          // session and from other jobs: the headless agent run reads and
          // writes files inside sessions/cron-<jobId>/, stable across
          // fires, so a recurring job's notes never mix into a chat's
          // private workspace (and never leak between jobs).
          sessionId: 'cron-${job.id}',
        );
        final SubagentOutcome outcome = outcomes.first;
        await _deliver(job, outcome.answer);
        return CronDispatchResult(
          ok: outcome.ok,
          detail: outcome.ok
              ? 'agent done: ${_truncate(outcome.answer, 120)}'
              : 'agent failed: ${_truncate(outcome.answer, 120)}',
        );
    }
  }

  /// Delivers an agent answer: always a local notification (falls back
  /// to the job name as title), plus an optional Telegram relay when the
  /// job carries bot token + chat id.
  Future<void> _deliver(CronJob job, String answer) async {
    final String title = job.notifTitle.trim().isEmpty
        ? job.name
        : job.notifTitle;
    await background.notifyDone(
      title: title,
      text: _truncate(answer, _maxNotifChars),
    );
    if (job.telegramToken.trim().isNotEmpty &&
        job.telegramChatId.trim().isNotEmpty) {
      await telegram.send(
        token: job.telegramToken,
        chatId: job.telegramChatId,
        text: answer,
      );
    }
  }

  static String _truncate(String text, int max) {
    final String flat = text.replaceAll('\n', ' ').trim();
    return flat.length <= max ? flat : '${flat.substring(0, max)}…';
  }
}

/// Pure decision core (unit-tested without timers or IO): which jobs are
/// due at [now], and how a job's bookkeeping looks after a run.
class CronSchedulerCore {
  const CronSchedulerCore();

  /// Jobs that must fire at [now]: enabled (job AND master switch), with
  /// a computed next run that is due. A job whose [CronJob.nextRunAtMs]
  /// is null (invalid expression, never scheduled) never fires.
  List<CronJob> dueJobs(CronState state, DateTime now) {
    if (!state.enabled) return const <CronJob>[];
    final int nowMs = now.millisecondsSinceEpoch;
    return <CronJob>[
      for (final CronJob job in state.jobs)
        if (job.enabled && job.nextRunAtMs != null && job.nextRunAtMs! <= nowMs)
          job,
    ];
  }

  /// Bookkeeping after one execution attempt: stamps the last run, stores
  /// the outcome detail and advances nextRunAt (recomputed from [now] so
  /// a slow or missed period can never cascade-fire).
  CronJob afterRun(
    CronJob job,
    DateTime now,
    bool ok,
    String detail,
    CronExpression parsed,
  ) {
    final DateTime? next = parsed.nextAfter(now);
    return job.copyWith(
      lastRunAtMs: now.millisecondsSinceEpoch,
      lastResultOk: ok,
      lastResult: detail,
      nextRunAtMs: next?.millisecondsSinceEpoch,
    );
  }

  /// Boot recovery: jobs whose nextRunAt passed while the app was CLOSED
  /// are re-anchored to the next future occurrence WITHOUT firing (no
  /// catch-up spam after a long absence). Jobs still in the future are
  /// left untouched. Returns null when nothing changed (no save needed).
  CronState? rescheduleMissed(CronState state, DateTime now) {
    bool changed = false;
    final List<CronJob> jobs = <CronJob>[];
    for (final CronJob job in state.jobs) {
      final int? nextMs = job.nextRunAtMs;
      if (!job.enabled ||
          nextMs == null ||
          nextMs > now.millisecondsSinceEpoch) {
        jobs.add(job);
        continue;
      }
      changed = true;
      try {
        final DateTime? next = CronExpression.parse(job.expression)
            .nextAfter(now);
        jobs.add(job.copyWith(nextRunAtMs: next?.millisecondsSinceEpoch));
      } on CronFormatException {
        jobs.add(job.copyWith(nextRunAtMs: null));
      }
    }
    if (!changed) return null;
    return state.copyWith(jobs: jobs);
  }
}

/// Riverpod controller mirroring the persisted [CronState] and exposing
/// the CRUD + bookkeeping mutations used by the manager screen and the
/// scheduler service.
class CronJobsController extends Notifier<CronState> {
  @override
  CronState build() => ref.watch(cronRepositoryProvider).load();

  CronRepository get _repo => ref.read(cronRepositoryProvider);

  DateTime get _now => ref.read(cronClockProvider)();

  Future<void> _persist(CronState next) async {
    state = next;
    try {
      await _repo.save(next);
    } catch (_) {
      // Degraded persistence: in-session state stays applied (same
      // trade-off as SettingsController.update).
    }
  }

  /// Adds or replaces [job]; nextRunAt is recomputed from the expression
  /// (the editor validates, but a bad expression must still never crash —
  /// it simply never fires with nextRunAt = null).
  Future<void> saveJob(CronJob job) async {
    int? nextMs;
    try {
      nextMs = CronExpression.parse(job.expression)
          .nextAfter(_now)
          ?.millisecondsSinceEpoch;
    } on CronFormatException {
      nextMs = null;
    }
    final CronJob stamped = job.copyWith(nextRunAtMs: nextMs);
    final List<CronJob> jobs = <CronJob>[
      for (final CronJob existing in state.jobs)
        if (existing.id == stamped.id) stamped else existing,
    ];
    if (!jobs.any((j) => j.id == stamped.id)) jobs.add(stamped);
    await _persist(state.copyWith(jobs: jobs));
  }

  Future<void> removeJob(String id) async {
    await _persist(
      state.copyWith(
        jobs: <CronJob>[
          for (final CronJob j in state.jobs)
            if (j.id != id) j,
        ],
        history: <CronRunEntry>[
          for (final CronRunEntry h in state.history)
            if (h.jobId != id) h,
        ],
      ),
    );
    // v1.67.0 — the agent action's per-job workspace (sessions/cron-<id>,
    // see DefaultCronDispatcher) is deleted WITH the job: a removed
    // job's notes must not linger in the sessions directory. Best-effort
    // — a failed cleanup never blocks the deletion.
    try {
      await ref.read(sessionSandboxProvider).deleteSession('cron-$id');
    } catch (_) {
      // Best effort: the store no longer references the folder.
    }
  }

  /// Master switch: pauses/resumes ALL jobs without deleting them.
  Future<void> setEnabled(bool enabled) async =>
      _persist(state.copyWith(enabled: enabled));

  /// Per-job enable toggle; re-anchors nextRun when re-enabled.
  Future<void> toggleJob(String id, bool enabled) async {
    CronJob? target;
    for (final CronJob j in state.jobs) {
      if (j.id == id) {
        target = j;
        break;
      }
    }
    if (target == null) return;
    int? nextMs = target.nextRunAtMs;
    if (enabled) {
      try {
        nextMs = CronExpression.parse(target.expression)
            .nextAfter(_now)
            ?.millisecondsSinceEpoch;
      } on CronFormatException {
        nextMs = null;
      }
    }
    await _persist(
      state.copyWith(
        jobs: <CronJob>[
          for (final CronJob j in state.jobs)
            if (j.id == id)
              j.copyWith(enabled: enabled, nextRunAtMs: nextMs)
            else
              j,
        ],
      ),
    );
  }

  /// Scheduler hook: applies the post-run bookkeeping and prepends a
  /// history entry (capped by the repository on save).
  Future<void> recordRun(
    CronJob updated,
    DateTime now,
    bool ok,
    String detail,
  ) async {
    await _persist(
      state.copyWith(
        jobs: <CronJob>[
          for (final CronJob j in state.jobs)
            if (j.id == updated.id) updated else j,
        ],
        history: <CronRunEntry>[
          CronRunEntry(
            jobId: updated.id,
            jobName: updated.name,
            atMs: now.millisecondsSinceEpoch,
            ok: ok,
            detail: detail,
          ),
          ...state.history,
        ],
      ),
    );
  }

  /// Scheduler hook: persists the advanced next occurrence BEFORE the
  /// action is dispatched — the "slot reservation" that takes a running
  /// job out of the due set (see CronSchedulerService._fire). No history
  /// row is written here; the run itself is recorded by [recordRun].
  Future<void> reserveNextRun(CronJob updated) async {
    await _persist(
      state.copyWith(
        jobs: <CronJob>[
          for (final CronJob j in state.jobs)
            if (j.id == updated.id) updated else j,
        ],
      ),
    );
  }

  /// Boot recovery (see [CronSchedulerCore.rescheduleMissed]).
  Future<void> rescheduleMissed() async {
    final CronState? next = const CronSchedulerCore().rescheduleMissed(
      state,
      _now,
    );
    if (next != null) await _persist(next);
  }
}

/// v1.67.0 — the logic behind the agent's scheduled-task tools
/// (`cron_list` / `cron_create` / `cron_toggle` / `cron_delete` /
/// `cron_run_now`): the same persisted store the Cron screen edits,
/// exposed model-facing. di.dart adapts this onto the UI-free cron
/// bridge (see services/cron_control.dart) the tool executor depends
/// on; that file documents the seam contract.
///
/// Session separation is enforced on create: a chat-action job created
/// from a conversation defaults its fire target to THAT conversation, so
/// recurring answers land exactly where the user asked — never in
/// another chat's history. `chatSessionId: ""` (or a session-less caller)
/// gets the editor's "new chat per fire" behavior instead.
class CronControlLogic {
  CronControlLogic({
    required this.controller,
    required this.readState,
    required this.runNowJob,
    required this.readStandby,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// The persisted-store controller (public mutations only: saveJob /
  /// toggleJob / setEnabled / removeJob).
  final CronJobsController controller;

  /// Live cron state read (Notifier.state is protected — observe only).
  final CronState Function() readState;

  /// "Run now" probe of the scheduler service (bookkeeping included).
  final Future<CronDispatchResult> Function(CronJob job) runNowJob;

  /// Whether assistant standby is on (the honest hint for the model).
  final bool Function() readStandby;

  final DateTime Function() _now;

  /// Model-facing overview: master switch, standby and every job row.
  Future<Map<String, dynamic>> list() async {
    final CronState state = readState();
    return <String, dynamic>{
      'ok': true,
      'master': state.enabled,
      'standby': readStandby(),
      'jobs': <Map<String, dynamic>>[
        for (final CronJob job in state.jobs) _row(job),
      ],
    };
  }

  /// Creates (or replaces by explicit name) one job from the normalized
  /// tool spec (see CronControlBridge.create in services/cron_control.dart).
  /// Never throws: every refusal is the returned map's `error`.
  Future<Map<String, dynamic>> create(
    Map<String, dynamic> spec,
    String? sessionId,
  ) async {
    final String expression = spec['expression']?.toString().trim() ?? '';
    if (expression.isEmpty) {
      return const <String, dynamic>{
        'ok': false,
        'error': 'expression is required',
      };
    }
    try {
      CronExpression.parse(expression);
    } on CronFormatException catch (e) {
      return <String, dynamic>{
        'ok': false,
        'error': 'invalid expression "$expression": ${e.message}',
      };
    }
    final CronActionKind action = cronActionKindFromName(
      spec['action']?.toString(),
    );
    final String prompt = spec['prompt']?.toString().trim() ?? '';
    // v1.67.0 — chat/agent actions are useless without a prompt: every
    // fire would fail with "empty prompt". Refuse at create time with the
    // same error-map shape the other refusals use.
    if ((action == CronActionKind.chat || action == CronActionKind.agent) &&
        prompt.isEmpty) {
      return const <String, dynamic>{
        'ok': false,
        'error': 'prompt is required for chat/agent actions',
      };
    }
    // Chat-action target resolution (session separation): explicit string
    // wins ("" = new chat per fire); omitted = the CALLING chat; a
    // session-less caller degrades to a new chat per fire.
    final String target;
    final Object? rawTarget = spec['chatSessionId'];
    if (rawTarget is String) {
      target = rawTarget.trim();
    } else {
      final String caller = (sessionId ?? '').trim();
      target = caller.isEmpty ? '' : caller;
    }
    final String wantedName = spec['name']?.toString().trim() ?? '';
    CronJob? existing;
    if (wantedName.isNotEmpty) {
      for (final CronJob job in readState().jobs) {
        if (job.name == wantedName) {
          existing = job;
          break;
        }
      }
    }
    final String name = wantedName.isNotEmpty
        ? wantedName
        : 'job-${newId().substring(0, 8)}';
    final String notifText = spec['notifText']?.toString() ?? '';
    final CronJob job = CronJob(
      id: existing?.id ?? newId(),
      name: name,
      expression: expression,
      action: action,
      agentPrompt: prompt,
      chatSessionId: action == CronActionKind.chat ? target : '',
      notifTitle: spec['notifTitle']?.toString() ?? '',
      notifText: notifText.isNotEmpty ? notifText : prompt,
      enabled: spec['enabled'] is bool ? spec['enabled'] as bool : true,
      createdAtMs: existing?.createdAtMs ?? _now().millisecondsSinceEpoch,
    );
    await controller.saveJob(job);
    final CronJob saved = _byId(job.id) ?? job;
    return <String, dynamic>{
      ..._row(saved),
      'ok': true,
      'replaced': existing != null,
      'hint': saved.nextRunAtMs == null
          ? 'the schedule never fires (invalid expression)'
          : 'next fire: ${CronControlLogic._format(saved.nextRunAtMs!)} — '
                'verify with cron_list; the fire needs the app running '
                '(background standby keeps it alive)',
    };
  }

  /// Enables/pauses one job by id or exact name.
  Future<Map<String, dynamic>> toggle(String idOrName, bool enabled) async {
    final CronJob? job = _resolve(idOrName);
    if (job == null) {
      return <String, dynamic>{
        'ok': false,
        'error': 'no scheduled task matches "$idOrName"',
      };
    }
    await controller.toggleJob(job.id, enabled);
    return <String, dynamic>{
      ..._row(job.copyWith(enabled: enabled)),
      'ok': true,
    };
  }

  /// The master switch: pauses/resumes every job at once.
  Future<Map<String, dynamic>> setMaster(bool enabled) async {
    await controller.setEnabled(enabled);
    return <String, dynamic>{'ok': true, 'master': enabled};
  }

  /// Deletes one job (and its history rows) by id or exact name.
  Future<Map<String, dynamic>> remove(String idOrName) async {
    final CronJob? job = _resolve(idOrName);
    if (job == null) {
      return <String, dynamic>{
        'ok': false,
        'error': 'no scheduled task matches "$idOrName"',
      };
    }
    await controller.removeJob(job.id);
    return <String, dynamic>{'ok': true, 'deleted': job.name};
  }

  /// Fires one job now (schedule untouched — the manual probe).
  Future<Map<String, dynamic>> runNow(String idOrName) async {
    final CronJob? job = _resolve(idOrName);
    if (job == null) {
      return <String, dynamic>{
        'ok': false,
        'error': 'no scheduled task matches "$idOrName"',
      };
    }
    final CronDispatchResult result = await runNowJob(job);
    return <String, dynamic>{
      'ok': result.ok,
      'name': job.name,
      'detail': result.detail,
    };
  }

  CronJob? _resolve(String idOrName) {
    final String key = idOrName.trim();
    if (key.isEmpty) return null;
    CronJob? byName;
    for (final CronJob job in readState().jobs) {
      if (job.id == key) return job;
      if (job.name == key) byName = job;
    }
    return byName;
  }

  CronJob? _byId(String id) {
    for (final CronJob job in readState().jobs) {
      if (job.id == id) return job;
    }
    return null;
  }

  /// The model-facing job row (subset of the editor's fields).
  Map<String, dynamic> _row(CronJob job) => <String, dynamic>{
    'id': job.id,
    'name': job.name,
    'expression': job.expression,
    'action': job.action.name,
    'enabled': job.enabled,
    if (job.chatSessionId.isNotEmpty) 'chatSessionId': job.chatSessionId,
    if (job.nextRunAtMs != null)
      'nextRunAt': CronControlLogic._format(job.nextRunAtMs!),
    if (job.lastRunAtMs != null)
      'lastRunAt': CronControlLogic._format(job.lastRunAtMs!),
    if (job.lastResult.isNotEmpty) 'lastResult': job.lastResult,
    'lastResultOk': job.lastResultOk,
  };

  /// Compact fixed-format time (locale-independent): `yyyy-MM-dd HH:mm`.
  static String _format(int millisecondsSinceEpoch) {
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(
      millisecondsSinceEpoch,
    );
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-'
        '${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }
}

/// Timer-driven service tying the repository, controller and dispatcher
/// together. Started once from main() (production boot) — deliberately
/// NOT from a widget's initState, so widget tests never inherit a
/// pending periodic timer.
class CronSchedulerService {
  CronSchedulerService({
    required this.controller,
    required this.readState,
    required this.dispatcher,
    this._core = const CronSchedulerCore(),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final CronJobsController controller;

  /// Reads the LIVE cron state through the provider (Notifier.state is
  /// protected — the service must observe state, never write it;
  /// mutations go through the controller methods only).
  final CronState Function() readState;
  final CronActionDispatcher dispatcher;
  final CronSchedulerCore _core;
  final DateTime Function() _now;

  Timer? _timer;

  /// Re-entrancy guard for [tick]: a slow dispatch (agent/chat/telegram)
  /// must not let the next periodic callback start a second, overlapping
  /// pass on top of it. Together with the pre-dispatch slot reservation in
  /// [_fire] this makes duplicate fires impossible while an action runs.
  bool _ticking = false;

  /// Whether the periodic tick is currently running (test/debug).
  bool get isRunning => _timer != null;

  /// Boots the scheduler: applies missed-run recovery, then starts the
  /// periodic tick. Safe to call twice (the second call is a no-op).
  Future<void> start() async {
    if (_timer != null) return;
    await controller.rescheduleMissed();
    _timer = Timer.periodic(cronTickInterval, (_) => tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// One scheduler pass: fire every due job, record the outcome. The due
  /// list is captured once; before each fire the job is re-checked so a
  /// save/toggle/disable during an earlier dispatch of the same pass
  /// cannot fire a job that was just removed or paused.
  Future<void> tick() async {
    if (_ticking) return; // one pass at a time — see [_ticking].
    _ticking = true;
    try {
      final DateTime now = _now();
      final List<CronJob> due = _core.dueJobs(readState(), now);
      for (final CronJob job in due) {
        final CronState fresh = readState();
        CronJob? current;
        for (final CronJob j in fresh.jobs) {
          if (j.id == job.id) {
            current = j;
            break;
          }
        }
        if (current == null ||
            !current.enabled ||
            !fresh.enabled ||
            current.nextRunAtMs == null ||
            current.nextRunAtMs! > now.millisecondsSinceEpoch) {
          continue;
        }
        await _fire(current, now);
      }
    } finally {
      _ticking = false;
    }
  }

  /// Fires one job immediately regardless of schedule ("Run now" in the
  /// manager). For a persisted job the next occurrence is re-anchored to
  /// "next after now" (the manual fire consumed the pending slot);
  /// bookkeeping/history is recorded exactly like a scheduled fire.
  Future<CronDispatchResult> runNow(CronJob job) => _fire(job, _now());

  Future<CronDispatchResult> _fire(CronJob job, DateTime now) async {
    CronJob stamped = job;
    if (job.id.isNotEmpty) {
      // Advance the schedule only for real (persisted) jobs — "run now"
      // probes keep their pending next occurrence. One-shot expressions
      // (no next occurrence) pin nextRunAt = null here exactly as before.
      try {
        final DateTime? next = CronExpression.parse(job.expression)
            .nextAfter(now);
        stamped = stamped.copyWith(nextRunAtMs: next?.millisecondsSinceEpoch);
      } on CronFormatException {
        stamped = stamped.copyWith(nextRunAtMs: null);
      }
      // Reserve the slot BEFORE dispatching: once the advanced nextRunAt
      // is persisted the job is no longer due, so the 15 s tick cannot
      // dispatch a second copy while a slow action (agent/chat/telegram)
      // is still running (duplicate notifications/messages/API spend).
      await controller.reserveNextRun(stamped);
    }
    CronDispatchResult result;
    try {
      result = await dispatcher.dispatch(job);
    } catch (error) {
      // The dispatcher contract says "never throw", but a programming
      // error must still degrade to a recorded failure, not a crash.
      result = CronDispatchResult(
        ok: false,
        detail: 'dispatcher error: $error',
      );
    }
    await controller.recordRun(
      stamped.copyWith(
        lastRunAtMs: now.millisecondsSinceEpoch,
        lastResultOk: result.ok,
        lastResult: result.detail,
      ),
      now,
      result.ok,
      result.detail,
    );
    return result;
  }
}
