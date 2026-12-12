/// v1.58.0 — the multilingual VOICE bridge onto the OpenCode Serve
/// EXECUTION engine.
library;

///
/// The voice-call controller delegates an execution-mode objective
/// here with ONE call and never owns runner internals: the bridge
/// wraps the objective in the v1.58.0 execution language block, drives
/// a TRANSIENT runner loop (persist false — nothing lands in the task
/// repository, while the session-registry binding under the run's
/// conversation key is still written for turn continuity), journals
/// the observed tool lines out as live progress, and answers a
/// [VoiceOpenCodeRun] the controller can speak, approve or abandon.
///
/// Turn-1 prompt composition — why [voiceExecutionPromptBlock] and not
/// the full voiceExecutionObjective wrapper: the runner PREPENDS
/// openCodeTaskProtocolHeader to the record's objective on turn 1
/// itself, so handing the runner the wrapper would render that
/// protocol block TWICE. The bridge instead sets the task objective to
/// the language block, a blank line, then the objective verbatim, and
/// lets the runner's own single header lead the turn — protocol block,
/// language rules, objective — the same three sections the wrapper
/// spells, with the protocol text appearing exactly once.
///
/// Approval round-trip: a paused run answers an approval row carrying
/// the 'action' and 'consequences' the agent proposed plus the
/// 'sessionId' and 'conversationKey' resume handles; the controller
/// feeds that whole map back as the resume call's pendingApproval, and
/// the runner's decision turn then re-prompts the SAME server session.

import 'package:http/http.dart' as http;

import '../models/models.dart' show newId;
import 'llm_client.dart' show LlmConfig;
import 'opencode_task_model.dart';
import 'opencode_task_runner.dart'
    show OpenCodeApprovalDecision, OpenCodeTaskRunner;
import 'voice_prompt_builder.dart' show voiceExecutionPromptBlock;

/// Approval-map key carrying the action the agent proposed.
const String _kActionKey = 'action';

/// Approval-map key carrying the consequences the agent stated.
const String _kConsequencesKey = 'consequences';

/// Approval-map key carrying the paused run's server session id — the
/// resume then re-prompts THAT session instead of resolving a new one.
const String _kSessionIdKey = 'sessionId';

/// Approval-map key carrying the paused run's registry conversation
/// key — the alternative resume handle when the session id itself was
/// not carried along.
const String _kConversationKeyKey = 'conversationKey';

/// The outcome of one voice-delegated execution run, flattened for the
/// voice-call controller: a lifecycle name it can switch on, the reply
/// it should SPEAK, the approval row it may need to ask about, and the
/// artifact paths worth mentioning aloud.
class VoiceOpenCodeRun {
  const VoiceOpenCodeRun({
    required this.status,
    required this.userLanguage,
    required this.summary,
    this.rawReply,
    this.approval,
    this.artifacts = const <String>[],
  });

  /// Terminal lifecycle name — the runner's OpenCodeTaskStatus.name
  /// ('completed', 'blocked', 'awaitingApproval', 'failed',
  /// 'aborted').
  final String status;

  /// Base language code the reply should be spoken in — the code the
  /// run was asked to converse in, passed back untouched.
  final String userLanguage;

  /// The agent's verified summary (completed) or blocker reason —
  /// what gets spoken when [rawReply] carries nothing.
  final String summary;

  /// FULL text of the final server turn — what gets spoken; null when
  /// the run ended without a turn worth reading aloud.
  final String? rawReply;

  /// The paused run's approval row — 'action' and 'consequences' plus
  /// the 'sessionId'/'conversationKey' resume handles — non-null only
  /// when status is awaitingApproval. Feeding the whole map back as
  /// the resume call's pendingApproval continues the paused session.
  final Map<String, String>? approval;

  /// Server-side file paths the run created or modified.
  final List<String> artifacts;
}

/// Runs [objective] as an execution task through [runner] with the
/// multilingual protocol: turn 1's prompt is the runner's own v1.57
/// protocol header followed by the composed language block
/// [voiceExecutionPromptBlock] and the objective verbatim, so the
/// agent works in English internally while conversing with the user
/// in [userLanguage].
///
/// The run is TRANSIENT — the task repository is never written. A
/// paused approval resumes when [pendingApproval] carries a parseable
/// 'action'/'consequences' pair (the map a paused run answered) and
/// [approvalDecision] names the user's choice; the optional
/// 'sessionId'/'conversationKey' keys steer the resume back onto the
/// paused session. Without a parseable pair the decision is ignored
/// and the call degrades to a fresh run.
///
/// [onProgress] receives every NEW journal line (tool activity and
/// run-level notes — live captions), [onDelta] streams the reply as
/// it arrives, [shouldAbort] stops the loop between steps, and
/// [callClient] exists as the test seam the scripted server rides.
Future<VoiceOpenCodeRun> runVoiceOpenCodeTask({
  required OpenCodeTaskRunner runner,
  required LlmConfig config,
  required String userLanguage,
  required String objective,
  OpenCodeApprovalDecision? approvalDecision,
  Map<String, String>? pendingApproval,
  void Function(String stepLine)? onProgress,
  void Function(String delta)? onDelta,
  bool Function()? shouldAbort,
  http.Client? callClient,
}) async {
  final String id = newId();
  final OpenCodeApprovalRequest? resume = _approvalOf(pendingApproval);
  final OpenCodeTaskRecord task = OpenCodeTaskRecord(
    id: id,
    objective: _wrappedObjective(userLanguage, objective),
    conversationKey: _conversationKeyOf(pendingApproval) ?? 'voice-$id',
    sessionId: _sessionIdOf(pendingApproval),
    status: resume == null
        ? OpenCodeTaskStatus.pending
        : OpenCodeTaskStatus.awaitingApproval,
    approval: resume,
  );

  // Latest record the runner's progress funnel showed — the paused
  // approval is read off it, exactly like the controller's own call
  // site reads the runner's awaiting-approval state.
  OpenCodeTaskRecord latest = task;
  int seenLogs = 0;
  final OpenCodeTaskResult result = await runner.run(
    task: task,
    config: config,
    persist: false,
    onProgress: (OpenCodeTaskRecord record) {
      latest = record;
      // The journal only ever appends — emit the new tail, one line
      // per callback, so a live UI can caption the run as it runs.
      final int count = record.logs.length;
      for (int i = seenLogs; i < count; i++) {
        onProgress?.call(record.logs[i].message);
      }
      seenLogs = count;
    },
    onDelta: onDelta,
    shouldAbort: shouldAbort,
    approvalDecision: approvalDecision,
    callClient: callClient,
  );

  final OpenCodeApprovalRequest? paused =
      result.status == OpenCodeTaskStatus.awaitingApproval
      ? latest.approval
      : null;
  final String reply = result.lastTurnContent;
  return VoiceOpenCodeRun(
    status: result.status.name,
    userLanguage: userLanguage,
    summary: result.summary,
    rawReply: reply.trim().isEmpty ? null : reply,
    approval: paused == null
        ? null
        : <String, String>{
            _kActionKey: paused.action,
            _kConsequencesKey: paused.consequences,
            _kSessionIdKey: latest.sessionId ?? '',
            _kConversationKeyKey: latest.conversationKey,
          },
    artifacts: result.artifacts,
  );
}

/// Turn-1 objective handed to the runner: the execution language
/// block, a blank line, the objective verbatim. The runner prepends
/// the v1.57 protocol header itself — see the library doc for why the
/// full wrapper is deliberately NOT used here.
String _wrappedObjective(String userLanguage, String objective) {
  final String block = voiceExecutionPromptBlock(userLanguage: userLanguage);
  return '$block\n\n$objective';
}

/// The approval row of a paused run, decoded off [pendingApproval] —
/// null unless both the action and the consequences read non-blank,
/// which is exactly the pair the detectors require.
OpenCodeApprovalRequest? _approvalOf(Map<String, String>? pending) {
  if (pending == null) return null;
  final String action = (pending[_kActionKey] ?? '').trim();
  final String consequences = (pending[_kConsequencesKey] ?? '').trim();
  if (action.isEmpty || consequences.isEmpty) return null;
  return OpenCodeApprovalRequest(action: action, consequences: consequences);
}

/// The paused run's session id when the caller carried it, else null —
/// the resume then re-prompts that session instead of a fresh one.
String? _sessionIdOf(Map<String, String>? pending) {
  final String id = (pending?[_kSessionIdKey] ?? '').trim();
  return id.isEmpty ? null : id;
}

/// The paused run's registry key when the caller carried it, else null
/// — used as the resume task's conversation key so the runner's
/// session resolve re-finds the registered session.
String? _conversationKeyOf(Map<String, String>? pending) {
  final String key = (pending?[_kConversationKeyKey] ?? '').trim();
  return key.isEmpty ? null : key;
}
