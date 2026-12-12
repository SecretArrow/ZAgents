/// v1.58.0 — the voice-call state machine: the screen's whole brain.
library;

import 'dart:async' show unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../di.dart' show llmClientProvider, settingsProvider;
import '../l10n/app_strings.dart' show AppStrings, appStringsFor;
import '../models/models.dart' show AppSettings, LlmEngine;
import 'llm_client.dart' show AssistantTurn, LlmClient, LlmConfig;
import 'opencode_client.dart' show OpenCodeServeClient;
import 'opencode_task_repository.dart' show OpenCodeTaskRepository;
import 'opencode_task_runner.dart'
    show OpenCodeApprovalDecision, OpenCodeTaskRunner;
import 'voice_language_commands.dart'
    show
        VoiceLanguageCommand,
        VoiceLanguageCommandType,
        parseVoiceLanguageCommand;
import 'voice_language_detector.dart'
    show VoiceLanguageConsensus, VoiceLanguageGuess;
import 'voice_languages.dart' show isKnownVoiceLanguage, voiceLanguageByCode;
import 'voice_prompt_builder.dart'
    show VoicePromptSpec, voiceChatPromptBlock, voiceLanguageSwitchNotice;
import 'voice_opencode_bridge.dart' show VoiceOpenCodeRun, runVoiceOpenCodeTask;
import 'voice_stt_service.dart' show VoiceSttService, voiceSttServiceProvider;
import 'voice_tts_service.dart' show VoiceTtsService, voiceTtsServiceProvider;

/// Lifecycle of one voice call, in order.
enum VoiceCallPhase {
  /// Ready checks (mic probe, TTS probe) are still running.
  connecting,

  /// Mic is open; the next final transcript will drive a turn.
  listening,

  /// The LLM turn is in flight.
  thinking,

  /// TTS is voicing the reply (a mic final barges in and cuts it).
  speaking,

  /// The user ended the call; mic and speaker are stopped.
  ended,
}

/// Sentinel distinguishing 'keep the old value' from 'set to null'.
const Object _unset = Object();

/// Everything the call screen renders. [userLanguage] is the DETECTED
/// base code of the user's speech (null until evidence); [pinnedLanguage]
/// is the response language a spoken command pinned (null = auto mode).
class VoiceCallState {
  const VoiceCallState({
    this.phase = VoiceCallPhase.connecting,
    this.userLanguage,
    this.pinnedLanguage,
    this.translationTarget,
    this.translationOnce = false,
    this.lastTranscript,
    this.lastReply,
    this.error,
    this.ttsSupported = true,
    this.pendingApproval,
    this.pendingObjective,
  });

  /// Where the call currently is.
  final VoiceCallPhase phase;

  /// Base code of the language the user is heard speaking ('id').
  final String? userLanguage;

  /// Base code pinned by a language command; null in auto mode.
  final String? pinnedLanguage;

  /// Continuous translation target base code, or null for none.
  final String? translationTarget;

  /// True while [translationTarget] covers only the NEXT reply.
  final bool translationOnce;

  /// Live caption — the last partial (or final) transcript.
  final String? lastTranscript;

  /// Text of the last spoken reply.
  final String? lastReply;

  /// Surfaced failure (LLM error, missing TTS voice, mic problem).
  final String? error;

  /// False once the reply language has no installed TTS voice.
  final bool ttsSupported;

  /// v1.58.0 — an execution-mode task parked on a consequential action:
  /// the bridge's awaitingApproval row (action, consequences and the
  /// resume handles). The next approve/deny utterance resumes the task.
  final Map<String, String>? pendingApproval;

  /// v1.58.0 — the objective the pending approval belongs to.
  final String? pendingObjective;

  VoiceCallState copyWith({
    VoiceCallPhase? phase,
    String? userLanguage,
    Object? pinnedLanguage = _unset,
    Object? translationTarget = _unset,
    bool? translationOnce,
    String? lastTranscript,
    String? lastReply,
    Object? error = _unset,
    bool? ttsSupported,
    Object? pendingApproval = _unset,
    String? pendingObjective,
  }) => VoiceCallState(
    phase: phase ?? this.phase,
    userLanguage: userLanguage ?? this.userLanguage,
    pinnedLanguage: pinnedLanguage == _unset
        ? this.pinnedLanguage
        : pinnedLanguage as String?,
    translationTarget: translationTarget == _unset
        ? this.translationTarget
        : translationTarget as String?,
    translationOnce: translationOnce ?? this.translationOnce,
    lastTranscript: lastTranscript ?? this.lastTranscript,
    lastReply: lastReply ?? this.lastReply,
    error: error == _unset ? this.error : error as String?,
    ttsSupported: ttsSupported ?? this.ttsSupported,
    pendingApproval: pendingApproval == _unset
        ? this.pendingApproval
        : pendingApproval as Map<String, String>?,
    pendingObjective: pendingObjective ?? this.pendingObjective,
  );
}

/// v1.58.0 — drives one whole voice call: STT finals in, commands,
/// detection, consensus, one LLM turn per utterance, TTS replies out.
///
/// Turn loop ([VoiceSttService.listen]'s `onFinal`):
/// 1. [parseVoiceLanguageCommand] runs FIRST. Language switches pin the
///    response language and speak a short ack in the NEW language (the
///    TTS re-language); translation/auto commands update the translation
///    target and ack. Commands never reach the LLM.
/// 2. Otherwise [VoiceLanguageConsensus.observe] folds the transcript
///    in. When the effective user language CHANGED and auto-detect is
///    on, STT restarts in the new locale (pre-warm steering — the
///    consensus answers with the pending guess precisely so engines may
///    be re-aimed before the flip settles) and the next prompt carries
///    [voiceLanguageSwitchNotice].
/// 3. Phase thinking; the turn is `[system: voiceChatPromptBlock(spec),
///    user: transcript]` against `ref.read(llmClientProvider)` with a
///    config built from settings — conversationKey LEFT NULL: an
///    OpenCode Serve transport then opens a THROWAWAY v1.56 session
///    (a voice call is a side conversation, never a persisted chat).
/// 4. Phase speaking; TTS voices the reply in the effective language at
///    the settings voice/rate, then the call listens again. The mic
///    stays open through thinking and speaking, so a final during
///    speaking BARGES IN: TTS is cut first, the new turn follows.
///
/// Everything is guarded — no throw escapes any method — and [end] is
/// idempotent. Deterministic seams for tests: `llmClientProvider`,
/// `voiceSttServiceProvider`, `voiceTtsServiceProvider` overrides.
class VoiceCallController extends Notifier<VoiceCallState> {
  final VoiceLanguageConsensus _consensus = VoiceLanguageConsensus();

  bool _started = false;
  bool _ended = false;
  bool _turnInFlight = false;
  String? _pendingFinal;

  @override
  VoiceCallState build() => const VoiceCallState();

  /// Ready checks plus the first listen. A dead mic ends the call with
  /// the permission-denied note; a dead TTS only marks [ttsSupported]
  /// false (replies then pass through silently). Re-opening a ended
  /// call restarts it fresh.
  Future<void> start() async {
    if (_started && state.phase != VoiceCallPhase.ended) return;
    _started = true;
    _ended = false;
    _consensus.reset();
    _pendingFinal = null;
    _update((VoiceCallState s) => const VoiceCallState());
    final AppStrings strings = _strings();
    final VoiceSttService stt = ref.read(voiceSttServiceProvider);
    final VoiceTtsService tts = ref.read(voiceTtsServiceProvider);
    bool micReady = false;
    try {
      micReady = await stt.isReady();
    } catch (_) {
      micReady = false;
    }
    if (!micReady) {
      _update(
        (VoiceCallState s) => s.copyWith(
          phase: VoiceCallPhase.ended,
          error: strings.voiceCallPermissionDenied,
        ),
      );
      return;
    }
    bool ttsReady = true;
    try {
      ttsReady = await tts.isReady();
    } catch (_) {
      ttsReady = false;
    }
    await _listenIn(_initialMicLocale());
    _update(
      (VoiceCallState s) =>
          s.copyWith(phase: VoiceCallPhase.listening, ttsSupported: ttsReady),
    );
  }

  /// Ends the call: STT and TTS stopped, phase ended. Idempotent — a
  /// second call neither re-stops engines nor clobbers state.
  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    _pendingFinal = null;
    try {
      await ref.read(voiceSttServiceProvider).stop();
    } catch (_) {
      // The mic is closed for the UI regardless.
    }
    try {
      await ref.read(voiceTtsServiceProvider).stop();
    } catch (_) {
      // Nothing was speaking anyway.
    }
    _update((VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.ended));
  }

  // ── STT callbacks ──────────────────────────────────────────────────────

  /// Live caption: the latest partial transcript.
  void _onPartial(String text) {
    _update((VoiceCallState s) => s.copyWith(lastTranscript: text));
  }

  /// One settled transcript — the whole turn entry point.
  void _onFinal(String transcript) {
    if (state.phase == VoiceCallPhase.ended) return;
    if (state.phase == VoiceCallPhase.speaking) {
      // Barge-in: cut the current utterance BEFORE the new turn runs.
      _cutSpeech();
    }
    // Newest un-started final wins; older ones were overtaken mid-air.
    _pendingFinal = transcript;
    _pumpTurns();
  }

  /// Recognizer noise that never deserves an error line.
  void _onSttError(String error) {
    if (error == 'error_no_match' || error == 'error_speech_timeout') return;
    _update((VoiceCallState s) => s.copyWith(error: error));
  }

  // ── turn machinery ─────────────────────────────────────────────────────

  void _pumpTurns() {
    if (_turnInFlight) return;
    if (state.phase == VoiceCallPhase.ended) {
      _pendingFinal = null;
      return;
    }
    final String? transcript = _pendingFinal;
    if (transcript == null) return;
    _pendingFinal = null;
    _turnInFlight = true;
    unawaited(
      _runTurnGuarded(transcript).whenComplete(() {
        _turnInFlight = false;
        _pumpTurns();
      }),
    );
  }

  /// [pumpTurns] body: one transcript, all failures folded into state.
  Future<void> _runTurnGuarded(String transcript) async {
    try {
      await _runTurn(transcript);
    } catch (error) {
      _update(
        (VoiceCallState s) => s.copyWith(
          phase: VoiceCallPhase.listening,
          error: error.toString(),
        ),
      );
    }
  }

  Future<void> _runTurn(String transcript) async {
    _update((VoiceCallState s) => s.copyWith(lastTranscript: transcript));
    // v1.58.0 — a parked execution approval is answered FIRST: the next
    // utterance is either a clear decision or a prompt to give one.
    if (state.pendingApproval != null) {
      final OpenCodeApprovalDecision? decision = _approvalDecisionOf(
        transcript,
      );
      if (decision != null) {
        await _resumeExecution(decision);
      } else {
        await _speakAck('Say approve or deny', baseCode: _replyLanguage());
      }
      return;
    }
    final VoiceLanguageCommand command = parseVoiceLanguageCommand(transcript);
    if (command.type != VoiceLanguageCommandType.none) {
      await _applyLanguageCommand(command);
      return;
    }
    final bool languageChanged = _observeLanguage(transcript);
    await _askAgent(transcript, languageChanged: languageChanged);
  }

  // ── language commands ──────────────────────────────────────────────────

  Future<void> _applyLanguageCommand(VoiceLanguageCommand command) async {
    switch (command.type) {
      case VoiceLanguageCommandType.languageSwitch:
      case VoiceLanguageCommandType.languageSwitchAnswer:
        final String code = command.code ?? 'en';
        _update(
          (VoiceCallState s) => s.copyWith(pinnedLanguage: code, error: null),
        );
        await _speakAck('OK, speaking ${_nameOf(code)}', baseCode: code);
      case VoiceLanguageCommandType.translationMode:
        final String? code = command.code;
        _update(
          (VoiceCallState s) => s.copyWith(
            translationTarget: code,
            translationOnce: false,
            error: null,
          ),
        );
        if (code != null) {
          await _speakAck(
            'OK, translating to ${_nameOf(code)}',
            baseCode: code,
          );
        } else {
          await _speakAck('OK, translation off', baseCode: _replyLanguage());
        }
      case VoiceLanguageCommandType.translateOnce:
        final String code = command.code ?? 'en';
        _update(
          (VoiceCallState s) => s.copyWith(
            translationTarget: code,
            translationOnce: true,
            error: null,
          ),
        );
        await _speakAck('OK, translating to ${_nameOf(code)}', baseCode: code);
      case VoiceLanguageCommandType.autoMode:
        _update((VoiceCallState s) => s.copyWith(pinnedLanguage: null));
        await _speakAck('OK, automatic language', baseCode: _replyLanguage());
      case VoiceLanguageCommandType.none:
        break;
    }
  }

  // ── detection + steering ───────────────────────────────────────────────

  /// Folds the transcript into the consensus; true when the effective
  /// user language CHANGED on this turn (drives the STT restart and
  /// the next prompt's switch notice). Null detections change nothing.
  bool _observeLanguage(String transcript) {
    final VoiceLanguageGuess? guess = _consensus.observe(transcript);
    final String? detected = guess?.code;
    if (detected == null || detected == state.userLanguage) return false;
    _update((VoiceCallState s) => s.copyWith(userLanguage: detected));
    if (_settings().voiceAutoDetect) {
      unawaited(_listenIn(detected));
    }
    return true;
  }

  /// (Re-)aims the mic at [localeCode] — the STT service's own live
  /// language switch (stop + fresh listen). Failure keeps the previous
  /// locale; recognition continues either way.
  Future<void> _listenIn(String localeCode) async {
    try {
      await ref
          .read(voiceSttServiceProvider)
          .listen(
            localeCode: localeCode,
            onPartial: _onPartial,
            onFinal: _onFinal,
            onError: _onSttError,
          );
    } catch (_) {
      // Recognition keeps running in its previous locale.
    }
  }

  // ── the LLM turn ───────────────────────────────────────────────────────

  Future<void> _askAgent(
    String transcript, {
    required bool languageChanged,
  }) async {
    final AppSettings settings = _settings();
    // v1.58.0 — EXECUTION mode: with the OpenCode Serve engine and the
    // execution toggle on, the utterance becomes an OBJECTIVE run on the
    // connected VM through the multilingual bridge — the VM-facing
    // instructions stay English while the reply is spoken in the user's
    // language (see voice_opencode_bridge.dart).
    if (settings.engine == LlmEngine.opencodeServe &&
        settings.opencodeExecutionMode) {
      await _runExecutionTask(transcript);
      return;
    }
    final VoicePromptSpec spec = VoicePromptSpec(
      userLanguage: state.userLanguage ?? 'en',
      responseLanguage: state.pinnedLanguage ?? _settingsResponseCode(),
      translationTarget: state.translationTarget,
    );
    final String block = voiceChatPromptBlock(spec);
    final String system = languageChanged
        ? '$block\n\n${voiceLanguageSwitchNotice(state.userLanguage ?? 'en')}'
        : block;
    _update((VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.thinking));
    // conversationKey is deliberately null: with the OpenCode Serve
    // engine active the transport opens a THROWAWAY v1.56 session (the
    // voice call is a side conversation, not a persisted chat); every
    // other engine ignores the key entirely.
    final LlmConfig config = LlmConfig(
      baseUrl: settings.baseUrl,
      apiKey: settings.apiKey,
      model: settings.model,
      engine: settings.engine,
    );
    final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[
      <String, dynamic>{'role': 'system', 'content': system},
      <String, dynamic>{'role': 'user', 'content': transcript},
    ];
    final AssistantTurn turn = await ref
        .read(llmClientProvider)
        .complete(config: config, messages: messages);
    final String reply = turn.content;
    _update((VoiceCallState s) => s.copyWith(lastReply: reply, error: null));
    await _speakReply(reply);
  }

  // ── execution-mode tasks (v1.58.0) ─────────────────────────────────────

  /// Maps a spoken decision to the bridge's decision enum — plain
  /// approve/deny words across the app's core languages; anything else
  /// is NOT a decision (the caller asks again).
  OpenCodeApprovalDecision? _approvalDecisionOf(String transcript) {
    final String t = transcript.trim().toLowerCase().replaceAll('[.,!?]', '');
    const Set<String> approveWords = <String>{
      'approve',
      'approved',
      'yes',
      'ok',
      'okay',
      'setuju',
      'iya',
      'ya',
    };
    const Set<String> denyWords = <String>{
      'deny',
      'denied',
      'no',
      'tolak',
      'jangan',
      'tidak',
    };
    if (approveWords.contains(t)) return OpenCodeApprovalDecision.approved;
    if (denyWords.contains(t)) return OpenCodeApprovalDecision.denied;
    return null;
  }

  /// Runs one utterance as an OpenCode Serve execution objective and
  /// speaks the outcome in the effective reply language.
  Future<void> _runExecutionTask(String transcript) async {
    final AppSettings settings = _settings();
    final LlmClient transport = ref.read(llmClientProvider);
    if (transport is! OpenCodeServeClient) {
      // Not the opencode transport (a test override, a provider swap):
      // fall through to the plain side-chat path instead of crashing.
      await _askAgentPlain(transcript);
      return;
    }
    _update((VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.thinking));
    final OpenCodeTaskRepository repository =
        await OpenCodeTaskRepository.create();
    final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
      client: transport,
      repository: repository,
    );
    final VoiceOpenCodeRun run = await runVoiceOpenCodeTask(
      runner: runner,
      config: _executionConfig(settings),
      userLanguage: _replyLanguage(),
      objective: transcript,
    );
    await _applyExecutionRun(run, transcript);
  }

  /// Resumes a parked approval with the user's decision.
  Future<void> _resumeExecution(OpenCodeApprovalDecision decision) async {
    final Map<String, String>? pending = state.pendingApproval;
    final String? objective = state.pendingObjective;
    _update(
      (VoiceCallState s) => s.copyWith(
        pendingApproval: null,
        pendingObjective: null,
        phase: VoiceCallPhase.thinking,
      ),
    );
    if (pending == null || objective == null) {
      await _speakAck('Task already closed', baseCode: _replyLanguage());
      return;
    }
    final AppSettings settings = _settings();
    final LlmClient transport = ref.read(llmClientProvider);
    if (transport is! OpenCodeServeClient) {
      await _speakAck('Task already closed', baseCode: _replyLanguage());
      return;
    }
    final OpenCodeTaskRepository repository =
        await OpenCodeTaskRepository.create();
    final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
      client: transport,
      repository: repository,
    );
    final VoiceOpenCodeRun run = await runVoiceOpenCodeTask(
      runner: runner,
      config: _executionConfig(settings),
      userLanguage: _replyLanguage(),
      objective: objective,
      approvalDecision: decision,
      pendingApproval: pending,
    );
    await _applyExecutionRun(run, objective);
  }

  /// Speaks one bridge outcome; the awaitingApproval run parks itself.
  Future<void> _applyExecutionRun(
    VoiceOpenCodeRun run,
    String objective,
  ) async {
    if (run.status == 'awaitingApproval' && run.approval != null) {
      final Map<String, String> approval = run.approval!;
      _update(
        (VoiceCallState s) => s.copyWith(
          pendingApproval: approval,
          pendingObjective: objective,
          lastReply: run.rawReply ?? run.summary,
          error: null,
        ),
      );
      final String question =
          'Approval required. Action: ${approval['action'] ?? ''}. '
          'Consequences: ${approval['consequences'] ?? ''}. '
          'Say approve or deny.';
      await _speakReply(question);
      return;
    }
    final String artifacts = run.artifacts.isEmpty
        ? ''
        : '\n\nArtifacts: ${run.artifacts.join(', ')}';
    switch (run.status) {
      case 'completed':
        await _speakReply('${run.rawReply ?? run.summary}$artifacts');
      case 'blocked':
        await _speakReply('Blocked: ${run.summary}');
      case 'aborted':
        _finishTurn();
      case 'failed':
        _update(
          (VoiceCallState s) =>
              s.copyWith(phase: VoiceCallPhase.listening, error: run.summary),
        );
      default:
        // running / pending — transient states the bridge never ends on;
        // treat like completed-without-artifacts to stay robust.
        await _speakReply(run.rawReply ?? run.summary);
    }
  }

  /// The plain side-chat path — the pre-v1.58 _askAgent body minus the
  /// language spec build, reused by the transport-fallback above.
  Future<void> _askAgentPlain(String transcript) async {
    await _askAgent(transcript, languageChanged: false);
  }

  LlmConfig _executionConfig(AppSettings settings) => LlmConfig(
    baseUrl: settings.baseUrl,
    apiKey: settings.apiKey,
    model: settings.model,
    engine: settings.engine,
  );

  // ── TTS ────────────────────────────────────────────────────────────────

  /// Voices one reply: the unsupported-language gate first (surfaced as
  /// [VoiceCallState.ttsSupported] false plus the localized hint —
  /// nothing is spoken, the call keeps listening), then the utterance
  /// in the effective language at the settings voice/rate, then back
  /// to listening.
  Future<void> _speakReply(String reply) async {
    final String baseCode = _replyLanguage();
    final AppStrings strings = _strings();
    final VoiceTtsService tts = ref.read(voiceTtsServiceProvider);
    bool supported = false;
    try {
      supported = await tts.supportsLanguage(baseCode);
    } catch (_) {
      supported = false;
    }
    if (!supported) {
      _update(
        (VoiceCallState s) => s.copyWith(
          ttsSupported: false,
          error: strings.voiceCallUnsupportedTts(_nameOf(baseCode)),
          phase: VoiceCallPhase.listening,
        ),
      );
      return;
    }
    _update(
      (VoiceCallState s) =>
          s.copyWith(ttsSupported: true, phase: VoiceCallPhase.speaking),
    );
    await _speakUtterance(tts, reply, baseCode);
    _finishTurn();
  }

  /// Short command acknowledgement, spoken in the command's language —
  /// the TTS re-language itself. Deliberately NOT gated on
  /// [VoiceTtsService.supportsLanguage]: the engine's own guarded call
  /// degrades to silence on a dead engine, and the hint for a missing
  /// language surfaces with the next real reply.
  Future<void> _speakAck(String ack, {required String baseCode}) async {
    _update((VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.speaking));
    await _speakUtterance(ref.read(voiceTtsServiceProvider), ack, baseCode);
    _finishTurn();
  }

  Future<void> _speakUtterance(
    VoiceTtsService tts,
    String text,
    String baseCode,
  ) async {
    final AppSettings settings = _settings();
    final double rate = _clampRate(settings.voiceSpeechRate);
    final String voice = settings.voiceTtsVoice.trim();
    try {
      await tts.speak(
        text,
        baseCode: baseCode,
        voiceName: voice.isEmpty ? null : voice,
        rate: rate,
      );
    } catch (_) {
      // The engine is gone — the call simply goes on muted.
    }
  }

  /// Back to listening after a turn; a one-shot translation target is
  /// consumed by the reply it rode on.
  void _finishTurn() {
    _update(
      (VoiceCallState s) => s.copyWith(
        phase: VoiceCallPhase.listening,
        error: null,
        translationTarget: s.translationOnce ? null : s.translationTarget,
        translationOnce: s.translationOnce ? false : null,
      ),
    );
  }

  /// Barge-in: cut the current utterance without waiting for it.
  void _cutSpeech() {
    try {
      unawaited(ref.read(voiceTtsServiceProvider).stop());
    } catch (_) {
      // Nothing to cut — the provider is already gone.
    }
  }

  // ── helpers ────────────────────────────────────────────────────────────

  /// The language the next reply is SPOKEN in: a command pin wins,
  /// then the settings pin, then the detected user language, then
  /// English.
  String _replyLanguage() {
    return state.pinnedLanguage ??
        _settingsResponseCode() ??
        state.userLanguage ??
        'en';
  }

  /// The settings response-language code, or null for 'auto' / unknown.
  String? _settingsResponseCode() {
    final String raw = _settings().voiceResponseLanguage.trim().toLowerCase();
    if (raw.isEmpty || raw == 'auto' || !isKnownVoiceLanguage(raw)) return null;
    return raw;
  }

  /// Mic locale for the first listen of a call: the pinned response
  /// language when one is set (the user usually speaks what they asked
  /// for), otherwise English — the detector steers from there.
  String _initialMicLocale() {
    return _settingsResponseCode() ?? 'en';
  }

  String _nameOf(String code) => voiceLanguageByCode(code)?.englishName ?? code;

  double _clampRate(double rate) => rate < 0.1 ? 0.1 : (rate > 2 ? 2 : rate);

  AppSettings _settings() => ref.read(settingsProvider);

  AppStrings _strings() => appStringsFor(_settings().languageCode);

  /// State write that can never throw out of a callback or a turn —
  /// a disposed notifier (call long over, screen gone) just drops it.
  void _update(VoiceCallState Function(VoiceCallState) change) {
    try {
      state = change(state);
    } catch (_) {
      // Intentionally ignored — see doc comment.
    }
  }
}

/// The call screen watches this; the entry point (S9's screen or any
/// orchestrator-wired button) reads `.notifier` and calls [start].
final voiceCallControllerProvider =
    NotifierProvider<VoiceCallController, VoiceCallState>(
      VoiceCallController.new,
    );
