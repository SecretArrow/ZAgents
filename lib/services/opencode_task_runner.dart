/// v1.57.0 — the EXECUTION engine for OpenCode Serve tasks.
library;

///
/// [OpenCodeTaskRunner.run] drives ONE delegated objective through a
/// server-owned session, turn after turn, until the executing agent
/// verifies the objective done (completed), reports a genuine blocker
/// (blocked), proposes a consequential action and pauses for the user
/// (awaiting approval), the user stops the run (aborted), or the step
/// budget runs out (blocked). The runner itself never executes
/// anything — the server's agent does the work with its own tools; the
/// runner prompts, observes the live tool events, journals every step
/// into the task repository and drives the lifecycle from the ZAGENTS
/// marker protocol (see [opencode_approval.dart]).
///
/// Failure policy around each turn: a 404 from a reused session heals
/// by forgetting the registry binding, creating a fresh session and
/// retrying the SAME turn once; connection-class errors back off and
/// retry at most twice ([backoff] injectable so tests run instantly);
/// an abort interrupts the session best-effort and parks the task;
/// every other [LlmException] fails the run with its message.
///
/// Transient runs (chat-initiated executions) pass `persist: false` and
/// leave the repository untouched — [onProgress] still fires on every
/// mutation so a live UI keeps working.

import 'package:http/http.dart' as http;

import 'llm_client.dart';
import 'opencode_approval.dart';
import 'opencode_client.dart';
import 'opencode_session_registry.dart';
import 'opencode_task_model.dart';
import 'opencode_task_repository.dart';

/// The user's answer to an awaiting-approval pause — handed back to
/// [OpenCodeTaskRunner.run] to resume the run from its decision.
enum OpenCodeApprovalDecision {
  /// Do the proposed action now, then continue the task.
  approved,

  /// Do NOT perform the proposed action; adjust the plan or report
  /// the blocker.
  denied,
}

/// Connection-error retries per turn before the run fails.
const int _kMaxConnectionRetries = 2;

/// Cap for the awaiting-approval result summary — the full reply can
/// be long; the tasks screen shows the journal for the whole text.
const int _kApprovalSummaryCap = 300;

/// The short continuation prompt for every turn after the first: the
/// protocol rules and the objective already sit in the session's
/// server-side context.
const String _kContinuePrompt =
    'Continue working toward the '
    'objective. Remember the final-message marker rules.';

DateTime _defaultClock() => DateTime.now();

/// Linear backoff between connection-error retries: 2s per attempt.
Duration _defaultBackoff(int attempt) => Duration(seconds: 2 * attempt);

/// Drives [OpenCodeTaskRecord] executions against OpenCode Serve and
/// classifies each reply through the ZAGENTS marker detectors — the
/// heart of EXECUTION mode.
class OpenCodeTaskRunner {
  OpenCodeTaskRunner({
    required this.client,
    required this.repository,
    this.backoff = _defaultBackoff,
    this.clock = _defaultClock,
  });

  /// The OpenCode Serve transport every prompt flows through.
  final OpenCodeServeClient client;

  /// Task persistence — every committed record lands here unless the
  /// run is transient (`persist: false`).
  final OpenCodeTaskRepository repository;

  /// Backoff before a connection-error retry; grows with the attempt.
  final Duration Function(int attempt) backoff;

  /// Time source for every stamp the runner writes.
  final DateTime Function() clock;

  /// Runs [task] to a lifecycle end and answers its outcome.
  ///
  /// The loop: resolve the session — the record's own id when present
  /// (a resume), else [OpenCodeServeClient.ensureSession] under the
  /// record's conversation key — then, while steps remain and no
  /// terminal marker arrived: check [shouldAbort], build this turn's
  /// prompt (the protocol header plus the objective on the first turn,
  /// a short continuation later, or the approval decision text when
  /// [approvalDecision] resumes an awaiting-approval run), run one
  /// [OpenCodeServeClient.runTurn] with the bounded recovery described
  /// in the library doc, persist the step checkpoint, then classify
  /// the reply: an approval request parks the run, a completion or a
  /// blocker ends it, anything else prompts the next turn. When
  /// [OpenCodeTaskRecord.maxSteps] runs out without a marker the task
  /// ends blocked.
  ///
  /// Every record mutation goes through one funnel: the repository
  /// save (skipped when `persist` is false), then [onProgress] —
  /// always, so a live UI can mirror the journal. Tool activity
  /// observed mid-turn appends tool-level journal lines the same way,
  /// persisted at the turn-end commit. All repository writes are
  /// awaited before the run moves on.
  Future<OpenCodeTaskResult> run({
    required OpenCodeTaskRecord task,
    required LlmConfig config,
    bool persist = true,
    void Function(OpenCodeTaskRecord updated)? onProgress,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    OpenCodeApprovalDecision? approvalDecision,
    http.Client? callClient,
  }) async {
    // One commit funnel: stamp, persist (unless transient), notify.
    Future<OpenCodeTaskRecord> commit(OpenCodeTaskRecord next) async {
      final OpenCodeTaskRecord stamped = next.copyWith(updatedAt: clock());
      if (persist) {
        await repository.save(stamped);
      }
      onProgress?.call(stamped);
      return stamped;
    }

    // v1.65.0 — AI-Only control mode fails the delegation BEFORE it
    // starts: the session this runner would drive carries a deny-all
    // ruleset (the server sends the model ZERO tools), so a delegated
    // objective could never touch the VM, let alone verify real work —
    // the run would just burn turns narrating. The record lands failed
    // with the actionable message; transient chat-side runs surface
    // the same text through their caller's error path.
    if (client.resolveControlMode() == OpenCodeControlMode.aiOnly) {
      const String message =
          'OpenCode Serve is in AI-Only mode — switch the control mode '
          'back to Full Control in Settings to delegate tasks to the VM.';
      final OpenCodeTaskRecord failed = await commit(
        task.copyWith(
          status: OpenCodeTaskStatus.failed,
          error: message,
          finishedAt: clock(),
        ),
      );
      return OpenCodeTaskResult(
        status: OpenCodeTaskStatus.failed,
        summary: message,
        turns: 0,
        artifacts: failed.artifacts,
        error: message,
      );
    }

    // The original task's approval — the decision text quotes it, even
    // though the record below drops it immediately.
    final OpenCodeApprovalRequest? resumeApproval = task.approval;
    OpenCodeApprovalDecision? resumeDecision = resumeApproval != null
        ? approvalDecision
        : null;

    OpenCodeTaskRecord record = task;
    if (resumeDecision != null) {
      record = record.clearApproval().withLog(
        OpenCodeTaskLogEntry(
          level: OpenCodeTaskLogLevel.approval,
          message: 'approval decided: ${resumeDecision.name}',
          at: clock(),
        ),
      );
      record = await commit(record);
    }

    record = await commit(
      record.copyWith(
        status: OpenCodeTaskStatus.running,
        startedAt: record.startedAt ?? clock(),
        // copyWith cannot reset a nullable to null — the stale error of
        // a resumed-failed task degrades to the empty string instead.
        error: '',
      ),
    );

    String sessionId = record.sessionId ?? '';
    if (sessionId.isEmpty) {
      sessionId = await client.ensureSession(
        config: config,
        conversationKey: _keyOrNull(record.conversationKey),
        callClient: callClient,
      );
      record = await commit(record.copyWith(sessionId: sessionId));
    }

    while (record.completedSteps < record.maxSteps) {
      if (shouldAbort?.call() ?? false) {
        await _interruptQuietly(config, sessionId, callClient);
        record = await commit(
          record.copyWith(
            status: OpenCodeTaskStatus.aborted,
            finishedAt: clock(),
          ),
        );
        return _resultOf(record, OpenCodeTaskStatus.aborted, 'stopped by user');
      }

      final String text;
      if (resumeDecision != null) {
        text = _approvalDecisionPrompt(resumeApproval!, resumeDecision);
        resumeDecision = null; // The decision covers exactly one turn.
      } else if (record.completedSteps == 0) {
        text = '${openCodeTaskProtocolHeader()}${record.objective}';
      } else {
        text = _kContinuePrompt;
      }

      // One turn with bounded recovery: a single 404 session heal, at
      // most two connection-error retries, everything else fatal.
      OpenCodeTurnOutcome? outcome;
      LlmException? fatal;
      bool turnAborted = false;
      bool healedSession = false;
      int connectionRetries = 0;
      while (true) {
        try {
          outcome = await client.runTurn(
            config: config,
            sessionId: sessionId,
            text: text,
            onDelta: onDelta,
            onToolActivity: (OpenCodeToolActivity activity) {
              record = record.withLog(
                OpenCodeTaskLogEntry(
                  level: OpenCodeTaskLogLevel.tool,
                  message: _toolLine(activity),
                  at: activity.at ?? clock(),
                ),
              );
              onProgress?.call(record);
            },
            shouldAbort: shouldAbort,
            callClient: callClient,
          );
          break;
        } on LlmAbortedException {
          turnAborted = true;
          break;
        } on LlmException catch (error) {
          if (error.statusCode == 404 && !healedSession) {
            healedSession = true;
            final String? fresh = await _healLostSession(
              config: config,
              record: record,
              callClient: callClient,
            );
            if (fresh != null) {
              sessionId = fresh;
              record = record.withLog(
                OpenCodeTaskLogEntry(
                  level: OpenCodeTaskLogLevel.info,
                  message: 'session lost — re-created',
                  at: clock(),
                ),
              );
              record = await commit(record.copyWith(sessionId: fresh));
              continue; // Retry the SAME turn exactly once.
            }
          }
          if (isRetryableLlmError(error) &&
              connectionRetries < _kMaxConnectionRetries) {
            connectionRetries++;
            record = record.withLog(
              OpenCodeTaskLogEntry(
                level: OpenCodeTaskLogLevel.error,
                message:
                    'connection error — retrying (attempt $connectionRetries)',
                at: clock(),
              ),
            );
            onProgress?.call(record); // Persisted at the turn-end commit.
            await Future<void>.delayed(backoff(connectionRetries));
            continue;
          }
          fatal = error;
          break;
        }
      }

      if (turnAborted) {
        await _interruptQuietly(config, sessionId, callClient);
        record = await commit(
          record.copyWith(
            status: OpenCodeTaskStatus.aborted,
            finishedAt: clock(),
          ),
        );
        return _resultOf(record, OpenCodeTaskStatus.aborted, 'stopped by user');
      }
      if (fatal != null) {
        record = await commit(
          record.copyWith(
            status: OpenCodeTaskStatus.failed,
            error: fatal.message,
            finishedAt: clock(),
          ),
        );
        return OpenCodeTaskResult(
          status: OpenCodeTaskStatus.failed,
          summary: fatal.message,
          turns: record.completedSteps,
          artifacts: record.artifacts,
          error: fatal.message,
        );
      }

      // The turn finished — persist the step checkpoint (with every
      // journal line the turn collected along the way).
      record = await commit(
        record.copyWith(completedSteps: record.completedSteps + 1),
      );

      // Protocol analysis; artifacts merge first so whichever branch
      // commits carries them.
      final OpenCodeTurnOutcome turn = outcome!;
      record = record.withArtifacts(detectOpenCodeArtifacts(turn.content));

      final OpenCodeApprovalRequest? approvalRequest =
          detectOpenCodeApprovalRequest(turn.content);
      if (approvalRequest != null) {
        // Paused, not ended: no finishedAt — the run resumes on the
        // decision turn.
        record = await commit(record.withApproval(approvalRequest));
        return OpenCodeTaskResult(
          status: OpenCodeTaskStatus.awaitingApproval,
          summary: _clipped(turn.content),
          turns: record.completedSteps,
          artifacts: record.artifacts,
          lastTurnContent: turn.content,
        );
      }
      final String? completion = detectOpenCodeCompletion(turn.content);
      if (completion != null) {
        record = await commit(
          record.copyWith(
            status: OpenCodeTaskStatus.completed,
            finishedAt: clock(),
          ),
        );
        return _resultOf(
          record,
          OpenCodeTaskStatus.completed,
          completion,
          lastTurnContent: turn.content,
        );
      }
      final String? blocker = detectOpenCodeBlocked(turn.content);
      if (blocker != null) {
        record = await commit(
          record.copyWith(
            status: OpenCodeTaskStatus.blocked,
            finishedAt: clock(),
          ),
        );
        return _resultOf(
          record,
          OpenCodeTaskStatus.blocked,
          blocker,
          lastTurnContent: turn.content,
        );
      }
      // No marker: a progress note — prompt the next turn.
    }

    // Budget exhausted without a marker: blocked, in the user's words.
    record = await commit(
      record.copyWith(status: OpenCodeTaskStatus.blocked, finishedAt: clock()),
    );
    return _resultOf(
      record,
      OpenCodeTaskStatus.blocked,
      'step budget (${record.maxSteps}) exhausted before the objective '
      'was reported complete',
    );
  }

  /// The 404 heal: forget the dead binding under the task's
  /// conversation key, create a FRESH session and re-bind it there.
  ///
  /// The fresh create deliberately goes through the UN-KEYED
  /// [OpenCodeServeClient.ensureSession] path — a keyed re-ensure
  /// would consult the client's lazily-cached registry, which still
  /// holds the dead row and would hand the SAME id back. Answers the
  /// new session id, or null when the heal itself failed (the original
  /// 404 then ends the run as a failure).
  Future<String?> _healLostSession({
    required LlmConfig config,
    required OpenCodeTaskRecord record,
    http.Client? callClient,
  }) async {
    try {
      final String key = record.conversationKey.trim();
      if (key.isEmpty) {
        return await client.ensureSession(
          config: config,
          callClient: callClient,
        );
      }
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      await registry.forget(key);
      final String fresh = await client.ensureSession(
        config: config,
        callClient: callClient,
      );
      final OpenCodeModelRef? modelRef = tryParseOpenCodeModelRef(config.model);
      await registry.save(
        key,
        OpenCodeSessionEntry(
          sessionId: fresh,
          providerId: modelRef?.providerID,
          modelId: modelRef?.id,
        ),
      );
      return fresh;
    } catch (_) {
      // The heal failed — keep the original 404 as the run's error.
      return null;
    }
  }

  /// Interrupts [sessionId] best-effort — an interrupt failure must
  /// never mask the abort it accompanies.
  Future<void> _interruptQuietly(
    LlmConfig config,
    String sessionId,
    http.Client? callClient,
  ) async {
    if (sessionId.isEmpty) {
      return;
    }
    try {
      await client.interruptSession(
        config: config,
        sessionId: sessionId,
        callClient: callClient,
      );
    } catch (_) {
      // Best-effort by contract.
    }
  }
}

/// The registry key for [key], or null when blank — the client then
/// creates a throwaway session instead of a registered one.
String? _keyOrNull(String key) => key.trim().isEmpty ? null : key;

/// The resume prompt for a decided approval — the decision itself,
/// verbatim, as this turn's user message.
String _approvalDecisionPrompt(
  OpenCodeApprovalRequest approval,
  OpenCodeApprovalDecision decision,
) {
  switch (decision) {
    case OpenCodeApprovalDecision.approved:
      return 'The user APPROVED the proposed action: ${approval.action}. '
          'Proceed with it now, then continue the task.';
    case OpenCodeApprovalDecision.denied:
      return 'The user DENIED the proposed action: ${approval.action}. '
          'Do NOT perform it. Adjust the plan, or end with '
          'ZAGENTS-BLOCKED: <reason> if nothing else can proceed.';
  }
}

/// One journal line per observed tool execution: '`<tool>: <state>`',
/// plus the detail suffix when the server attached one.
String _toolLine(OpenCodeToolActivity activity) {
  final String detail = activity.detail ?? '';
  return detail.isEmpty
      ? '${activity.tool}: ${activity.state}'
      : '${activity.tool}: ${activity.state} — $detail';
}

/// The awaiting-approval summary: the agent's reply, trimmed and
/// clipped to [_kApprovalSummaryCap] characters.
String _clipped(String text) {
  final String trimmed = text.trim();
  if (trimmed.length <= _kApprovalSummaryCap) {
    return trimmed;
  }
  return trimmed.substring(0, _kApprovalSummaryCap);
}

/// Result shape shared by the terminal branches: status and summary
/// off the record's own step count and artifact trail.
OpenCodeTaskResult _resultOf(
  OpenCodeTaskRecord record,
  OpenCodeTaskStatus status,
  String summary, {
  String lastTurnContent = '',
}) => OpenCodeTaskResult(
  status: status,
  summary: summary,
  turns: record.completedSteps,
  artifacts: record.artifacts,
  lastTurnContent: lastTurnContent,
);
