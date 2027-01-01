/// v1.59.0 — the voice-call state machine: the panel's whole brain,
/// anchored in the OPEN CHAT.
library;

import 'dart:async' show Completer, Timer, unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../di.dart'
    show
        chatControllerProvider,
        llmClientProvider,
        settingsProvider,
        speechServiceProvider;
import '../l10n/app_strings.dart' show AppStrings, appStringsFor;
import '../models/models.dart'
    show AppSettings, ChatMessage, Role, clampVoiceSilenceSeconds;
import 'agent_controller.dart' show ChatState;
import 'llm_client.dart' show AssistantTurn, LlmConfig;
import 'voice_echo_guard.dart' show VoiceEchoGuard;
import 'voice_language_commands.dart'
    show
        VoiceLanguageCommand,
        VoiceLanguageCommandType,
        parseVoiceLanguageCommand;
import 'voice_language_detector.dart'
    show VoiceLanguageConsensus, VoiceLanguageGuess;
import 'voice_languages.dart' show isKnownVoiceLanguage, voiceLanguageByCode;
import 'voice_prompt_builder.dart'
    show voiceReplyDirective, voiceTranscriptRefinePrompt;
import 'voice_stt_service.dart' show VoiceSttService, voiceSttServiceProvider;
import 'voice_tts_service.dart' show VoiceTtsService, voiceTtsServiceProvider;

/// Lifecycle of one voice call, in order.
enum VoiceCallPhase {
  /// Ready checks (mic probe, TTS probe) are still running.
  connecting,

  /// Mic is open; the next final transcript will drive a turn.
  listening,

  /// The utterance is being refined / the chat's agent turn is in flight.
  thinking,

  /// TTS is voicing the chat's reply (a mic final barges in and cuts it).
  speaking,

  /// The user ended the call (or it never started); mic and speaker are
  /// stopped. The INITIAL provider state is also `ended` — a call exists
  /// only after [VoiceCallController.start] flips the phase to connecting.
  ended,
}

/// Sentinel distinguishing 'keep the old value' from 'set to null'.
const Object _unset = Object();

/// Everything the call panel renders. [userLanguage] is the DETECTED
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
    this.startedAt,
    this.queuedTurns = 0,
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

  /// Text of the last spoken reply (the chat's own reply bubble carries
  /// the same text — this field feeds the panel's a11y semantics).
  final String? lastReply;

  /// Surfaced failure (mic problem, busy chat, TTS gap).
  final String? error;

  /// False once the reply language has no installed TTS voice.
  final bool ttsSupported;

  /// v1.71.0 — wall-clock epoch-ms of the call's [start]; drives the
  /// panel's live duration timer.
  final int? startedAt;

  /// v1.71.0 — utterances queued while the agent works (the panel's
  /// queue badge — the user can tell 1 from 5 waiting prompts).
  final int queuedTurns;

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
    int? startedAt,
    int? queuedTurns,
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
    startedAt: startedAt ?? this.startedAt,
    queuedTurns: queuedTurns ?? this.queuedTurns,
  );
}

/// v1.60.0 — drives one whole voice call, ANCHORED IN THE OPEN CHAT:
/// the call never leaves the chat page, every utterance is written into
/// the chat that is on screen, and the chat's own reply is spoken
/// aloud. It is a REAL two-way line: always on, always listening,
/// turn after turn — and only the hang-up ([end]) stops it.
///
/// v1.66.0 — the SILENCE SENTENCE: the mic now ends every utterance on
/// the user's own terms. The configured silence threshold
/// ([AppSettings.voiceSilenceSeconds], default 2s, editable in Voice
/// settings) rides every listen session; when no new recognized words
/// arrive for that long, the plugin flushes the session and the words
/// collected up to the silence land as ONE settled final — the
/// sentence that is processed as a chat prompt, exactly like typing it.
/// The line then re-arms and keeps listening for the NEXT utterance:
/// speak, pause two seconds, speak again — two turns, one call, nothing
/// but the hang-up button ever closes it.
///
/// v1.62.0 — the line is a PROMPT QUEUE that keeps multitasking: the
/// mic stays open through EVERY phase, and every settled transcript
/// is one queued prompt — worked strictly in speaking order, exactly
/// like the user typing the same words into the composer message by
/// message. Speaking while the agent thinks, works a long tool run or
/// answers aloud simply QUEUES the instruction behind the current
/// turn; nothing spoken is ever overwritten or dropped. A busy chat
/// that outlives the patience cap sends the utterance back to the
/// HEAD of the queue instead of discarding it — the agent finishes,
/// the instruction lands next, exactly like a typed prompt that had
/// to wait its turn. A barge-in during TTS cuts the utterance and
/// releases the speaking turn IMMEDIATELY (a cut completer, so even
/// an engine whose speak() future never settles cannot wedge the
/// turn loop), and the new turn follows.
///
/// Turn loop ([VoiceSttService.listen]'s `onFinal`):
/// 1. [parseVoiceLanguageCommand] runs FIRST. Language switches pin the
///    response language and speak a short ack in the NEW language (the
///    TTS re-language); translation/auto commands update the translation
///    target and ack. Commands never reach the chat.
/// 2. Otherwise [VoiceLanguageConsensus.observe] folds the transcript
///    in. When the effective user language CHANGED and auto-detect is
///    on, STT restarts in the new locale (pre-warm steering) and the
///    turn is flagged so the reply directive carries the switch notice.
/// 3. AI-assisted processing ([AppSettings.voiceAiProcessing], default
///    on): the raw transcript is first REFINED by the configured AI
///    provider — fillers, punctuation and mis-hearings fixed — instead
///    of trusting the on-device recognizer verbatim.
/// 4. Phase thinking; the (refined) utterance is sent through
///    [ChatController.send] with the [voiceReplyDirective] appended to
///    that run's system prompt. The text lands in the OPEN chat as a
///    normal user message, the full chat pipeline answers (context,
///    tools, modules, skills), and the reply is visible in the chat.
///    A busy chat (typed run in flight) is WAITED FOR, never barged
///    into.
/// 5. The run's final reply message is extracted; phase speaking; TTS
///    voices it in the effective language at the settings voice/rate;
///    then the call listens again and the next queued prompt runs.
///
/// v1.60.0 — the line is CONTINUOUS and two-way:
/// * the mic runs in call mode ([VoiceSttService.listen]'s
///   `autoRestart: true`): the platform ends a dictation session after
///   EVERY settled utterance, silence timeout and error on Android, and
///   the service re-arms itself each time — one conversation's ears
///   from "hello" to hang-up, never a one-shot dictation;
/// * the mic stays open through thinking and speaking, so a final
///   during speaking BARGES IN: TTS is cut first, the new turn follows;
/// * an open mic over an open speaker hears the call's own voice, so
///   every settled transcript passes [VoiceEchoGuard] first — the
///   assistant's own words are dropped as self-audio instead of
///   becoming a turn it would answer itself with;
/// * nothing but the hang-up ends the call: failures surface on the
///   panel's error line and the line stays open.
///
/// Everything is guarded — no throw escapes any method — and [end] is
/// idempotent. Deterministic seams for tests: `llmClientProvider`,
/// `voiceSttServiceProvider`, `voiceTtsServiceProvider` overrides.
class VoiceCallController extends Notifier<VoiceCallState> {
  final VoiceLanguageConsensus _consensus = VoiceLanguageConsensus();

  /// v1.60.0 — the self-audio shield: the mic hears the speaker's own
  /// voice during speaking, so every settled transcript passes here
  /// before it may become a turn (see [VoiceEchoGuard]).
  final VoiceEchoGuard _echoGuard = VoiceEchoGuard();

  /// v1.59.3 — waiter registry fed by the chat state stream (see
  /// [build]): busy-wait and turn-outcome waiters register a release
  /// probe here; the single chat listener runs every probe per state
  /// change. Closures complete the waiters they own and remove
  /// themselves afterwards.
  final List<void Function(ChatState)> _chatProbes =
      <void Function(ChatState)>[];

  /// v1.62.0 — the PROMPT QUEUE: settled utterances waiting to become
  /// chat turns, in speaking order. Every entry is one prompt, worked
  /// one by one exactly like the same words typed into the composer.
  /// Bounded so a noisy line can never grow it without limit.
  final List<_VoiceTurn> _pendingTurns = <_VoiceTurn>[];

  /// v1.62.0 — cap for the prompt queue: past it the OLDEST entry is
  /// dropped (the user would have to repeat that one anyway).
  static const int _maxQueuedTurns = 8;

  bool _started = false;
  bool _ended = false;
  bool _turnInFlight = false;

  /// v1.71.0 — the in-flight turn's RAW transcript + whether it has
  /// already been DISPATCHED to the chat. Platforms that re-deliver a
  /// growing utterance as cumulative finals can land an extension of
  /// the ALREADY-POPPED turn while it is being refined/sent: without
  /// this shield the same words become a second near-duplicate prompt
  /// ("kok dijawab dua kali"). Extensions before dispatch are dropped;
  /// after dispatch they are genuinely new words and queue normally.
  String? _inFlightRaw;
  bool _inFlightDispatched = false;

  /// v1.62.0 — the call generation: bumped by every [start]. A turn is
  /// STALE once its call ended (hang-up) or a fresh call began — stale
  /// turns abandon at their next checkpoint and never re-queue, never
  /// re-send, never speak, and never touch the new call's flags.
  int _callEpoch = 0;

  /// True when [turn] no longer belongs to the live call.
  bool _stale(_VoiceTurn turn) =>
      turn.epoch != _callEpoch || state.phase == VoiceCallPhase.ended;

  /// v1.69.6 — [start]'s own race guard: a hang-up (or a fresh restart)
  /// that lands while [start] awaits its ready probes or the first
  /// listen must win — the overtaken start abandons at its next
  /// checkpoint and never re-opens the mic, never touches the live
  /// call's state (the panel resurrecting after hang-up) and never flips
  /// the phase. A HUNG-UP also stops the STT this start may have opened
  /// after [end] already ran (nothing else would close that mic — later
  /// [end] calls return early); a start superseded by a NEWER call
  /// leaves the mic alone: the new call owns it now.
  Future<bool> _startOvertaken(int epoch) async {
    if (epoch == _callEpoch && !_ended) return false;
    if (_ended) {
      try {
        await ref.read(voiceSttServiceProvider).stop();
      } catch (_) {
        // The mic is closed for the UI regardless.
      }
    }
    return true;
  }

  /// v1.62.0 — the barge-in release: completes the moment the current
  /// utterance is cut (barge-in, hang-up, restart), so the turn loop
  /// can never wedge on an engine speak() future that never settles.
  Completer<void>? _speechCut;

  @override
  VoiceCallState build() {
    // The chat state stream drives the turn machinery's waits — the
    // one listener every waiter rides (a Notifier ref in riverpod 2.x
    // has no listenManual; build-time listen is the sanctioned spot,
    // re-established on rebuild). Callbacks only ever COMPLETE
    // waiters, never write state.
    ref.listen<ChatState>(chatControllerProvider, (
      ChatState? previous,
      ChatState next,
    ) {
      for (final void Function(ChatState) probe in List.of(_chatProbes)) {
        probe(next);
      }
    });
    return const VoiceCallState(phase: VoiceCallPhase.ended);
  }

  /// Ready checks plus the first listen. A dead mic ends the call with
  /// the permission-denied note; a dead TTS only marks [ttsSupported]
  /// false (replies then pass through silently). Re-opening an ended
  /// call restarts it fresh.
  Future<void> start() async {
    if (_started && state.phase != VoiceCallPhase.ended) return;
    _started = true;
    _ended = false;
    _consensus.reset();
    // v1.62.0 — a fresh call starts from a CLEAN turn loop: the queue
    // empties, a stuck in-flight flag from a dead previous call
    // clears, and a still-hanging speak (if any) is cut — the new
    // call's first turn must never wait on the old call's corpse.
    _callEpoch++;
    // v1.69.6 — this start's generation: every checkpoint below compares
    // it against the live call, so a hang-up or restart that lands in
    // any of the awaits abandons the start instead of resurrecting it.
    final int epoch = _callEpoch;
    _pendingTurns.clear();
    _turnInFlight = false;
    _inFlightRaw = null;
    _inFlightDispatched = false;
    _cutSpeech();
    // v1.71.0 — the panel's duration timer starts here.
    _update(
      (VoiceCallState s) =>
          VoiceCallState(startedAt: DateTime.now().millisecondsSinceEpoch),
    );
    // v1.62.0 — one platform recognizer, one owner: a composer
    // dictation still running would be torn down by the call's own
    // listen anyway — stopping it here keeps the composer's UI state
    // honest (its listening flag drops through its own onEnd).
    try {
      await ref.read(speechServiceProvider).stop();
    } catch (_) {
      // No dictation was running — the mic is the call's alone.
    }
    if (await _startOvertaken(epoch)) return;
    final AppStrings strings = _strings();
    final VoiceSttService stt = ref.read(voiceSttServiceProvider);
    final VoiceTtsService tts = ref.read(voiceTtsServiceProvider);
    bool micReady = false;
    try {
      micReady = await stt.isReady();
    } catch (_) {
      micReady = false;
    }
    if (await _startOvertaken(epoch)) return;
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
    if (await _startOvertaken(epoch)) return;
    await _listenIn(_initialMicLocale());
    // The listen above may have opened the mic AFTER a hang-up raced
    // these awaits — the guard closes it and leaves the ended phase be.
    if (await _startOvertaken(epoch)) return;
    _update(
      (VoiceCallState s) =>
          s.copyWith(phase: VoiceCallPhase.listening, ttsSupported: ttsReady),
    );
  }

  /// Ends the call: STT and TTS stopped, phase ended. Idempotent — a
  /// second call neither re-stops engines nor clobbers state. A chat
  /// run started by a voice turn is NOT stopped: the call is over, the
  /// chat's own reply still lands in the transcript.
  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    _pendingTurns.clear();
    // v1.62.0 — release a hanging speak first (the cut completer), so
    // the turn loop unwinds even on an engine whose speak() future
    // never settles; the engines stop right after.
    _cutSpeech();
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

  /// Closes a DEAD call's note: a call that never came up (mic denied)
  /// leaves its error on screen so the user sees why; [dismiss] clears
  /// it and hides the panel. end() alone keeps the note readable.
  Future<void> dismiss() async {
    await end();
    _update((VoiceCallState s) => s.copyWith(error: null));
  }

  // ── STT callbacks ──────────────────────────────────────────────────────

  /// Live caption: the latest partial transcript.
  void _onPartial(String text) {
    // v1.71.0 — while the reply is being SPOKEN the open mic hears the
    // speaker: echo-like partials (the same shield the finals use) must
    // not overwrite the live caption with the assistant's own words.
    // Barge-in speech says something ELSE and passes.
    if (state.phase == VoiceCallPhase.speaking && _echoGuard.swallows(text)) {
      return;
    }
    _update((VoiceCallState s) => s.copyWith(lastTranscript: text));
  }

  /// v1.71.0 — mirrors the queue length into the state (the panel's
  /// N-queued badge).
  void _syncQueueCount() {
    _update(
      (VoiceCallState s) => s.copyWith(queuedTurns: _pendingTurns.length),
    );
  }

  /// One settled transcript — the whole turn entry point.
  void _onFinal(String transcript) {
    if (state.phase == VoiceCallPhase.ended) return;
    final String trimmed = transcript.trim();
    // Recognizer noise — an empty transcript is never a turn.
    if (trimmed.isEmpty) return;
    // The mic heard the call's own voice through the speaker —
    // self-audio, not the user. The line stays open; the echo just
    // never becomes a turn the agent would answer itself with.
    if (_echoGuard.swallows(trimmed)) return;
    if (state.phase == VoiceCallPhase.speaking) {
      // Barge-in: cut the current utterance BEFORE the new turn runs.
      _cutSpeech();
    }
    // v1.62.0 — the line is a PROMPT QUEUE: every settled utterance is
    // its own queued prompt, worked in speaking order (the old
    // newest-wins slot silently DISCARDED everything the user said
    // while the agent worked — multitasking starts with not losing
    // the words). Some platforms re-deliver one growing utterance as
    // CUMULATIVE finals (a, a b, a b c): a new final that starts with
    // the still-QUEUED previous one REPLACES it (the same words, more
    // of them) instead of queueing a near-duplicate prompt.
    final bool cumulativeQueued =
        _pendingTurns.isNotEmpty &&
        _extendsText(trimmed, _pendingTurns.last.text);
    // v1.71.0 — the IN-FLIGHT twin: an extension of the turn currently
    // being refined/sent (not yet dispatched) replaces nothing and
    // queues nothing — it IS that turn, with more words.
    final String? inFlightRaw = _inFlightRaw;
    final bool cumulativeInFlight =
        inFlightRaw != null &&
        !_inFlightDispatched &&
        _turnInFlight &&
        _extendsText(trimmed, inFlightRaw);
    if (cumulativeInFlight) {
      // The in-flight turn keeps its raw text: by the time the
      // extension arrived, the refine (or the dispatch) already consumed
      // the earlier fragment — the platform's own next final will carry
      // the full sentence if it truly continues.
      _pumpTurns();
      return;
    }
    final bool cumulative = cumulativeQueued;
    if (cumulative) {
      _pendingTurns.last = _VoiceTurn(
        trimmed,
        refined: _pendingTurns.last.refined,
        languageChanged: _pendingTurns.last.languageChanged,
        epoch: _pendingTurns.last.epoch,
      );
    } else {
      if (_pendingTurns.length >= _maxQueuedTurns) {
        _pendingTurns.removeAt(0);
      }
      _pendingTurns.add(_VoiceTurn(trimmed, epoch: _callEpoch));
    }
    _syncQueueCount();
    _pumpTurns();
  }

  /// v1.62.0 — case/whitespace-tolerant prefix test for the cumulative
  /// final re-delivery shield (see [_onFinal]). An EXACT re-delivery of
  /// the queued tail counts too (some platforms re-send the same final
  /// verbatim before the session ends).
  bool _extendsText(String candidate, String base) {
    String squash(String text) =>
        text.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
    final String c = squash(candidate);
    final String b = squash(base);
    return c.startsWith(b);
  }

  /// Recognizer noise that never deserves an error line.
  void _onSttError(String error) {
    if (error == 'error_no_match' || error == 'error_speech_timeout') {
      return;
    }
    // v1.62.0 — the OS revoked the mic mid-call (the recognizer loop
    // disarmed instantly): the line cannot come back without a
    // permission re-grant, so the call ends with the honest note
    // instead of pretending to listen.
    if (error == 'error_permission' ||
        error == 'error_insufficient_permissions') {
      _pendingTurns.clear();
      _cutSpeech();
      _update(
        (VoiceCallState s) => s.copyWith(
          phase: VoiceCallPhase.ended,
          error: _strings().voiceCallPermissionDenied,
        ),
      );
      return;
    }
    // v1.60.0 — the continuous mic gave up re-arming: surface a
    // human line, and keep the CALL up (only the hang-up ends it).
    if (error == 'error_listening_failed') {
      _update(
        (VoiceCallState s) => s.copyWith(error: _strings().voiceCallMicLost),
      );
      return;
    }
    _update((VoiceCallState s) => s.copyWith(error: error));
  }

  // ── turn machinery ─────────────────────────────────────────────

  /// v1.62.0 — works the PROMPT QUEUE strictly in order: at most one
  /// turn runs at a time (the chat pipeline is single-run per session,
  /// and spoken prompts queue in front of it exactly like typed ones);
  /// everything settled while a turn runs waits behind it, and the
  /// pump re-runs after every completion.
  void _pumpTurns() {
    if (_turnInFlight) return;
    if (state.phase == VoiceCallPhase.ended) {
      _pendingTurns.clear();
      return;
    }
    if (_pendingTurns.isEmpty) return;
    final _VoiceTurn turn = _pendingTurns.removeAt(0);
    _turnInFlight = true;
    _inFlightRaw = turn.text;
    _inFlightDispatched = false;
    _syncQueueCount();
    unawaited(
      _runTurnGuarded(turn).whenComplete(() {
        // v1.62.0 — only the LIVE call's turns may touch the loop's
        // flags: a stale completion (the call ended and restarted while
        // this turn was parked) must never flip the flag under the new
        // call's in-flight turn.
        if (!_stale(turn)) {
          _turnInFlight = false;
          _inFlightRaw = null;
          _inFlightDispatched = false;
          _pumpTurns();
        }
      }),
    );
  }

  /// [pumpTurns] body: one transcript, all failures folded into state.
  Future<void> _runTurnGuarded(_VoiceTurn turn) async {
    try {
      await _runTurn(turn);
    } catch (error) {
      // v1.69.6 — a failed turn of an ENDED (or restarted) call must
      // never resurrect the panel: the error line belongs to the live
      // call only.
      if (_stale(turn)) return;
      _update(
        (VoiceCallState s) => s.copyWith(
          phase: VoiceCallPhase.listening,
          error: error.toString(),
        ),
      );
    }
  }

  Future<void> _runTurn(_VoiceTurn turn) async {
    _update((VoiceCallState s) => s.copyWith(lastTranscript: turn.text));
    if (!turn.refined) {
      final VoiceLanguageCommand command = parseVoiceLanguageCommand(turn.text);
      if (command.type != VoiceLanguageCommandType.none) {
        await _applyLanguageCommand(command);
        return;
      }
    }
    bool languageChanged = turn.languageChanged;
    if (!turn.refined) {
      languageChanged = _observeLanguage(turn.text);
    }
    await _runChatTurn(turn, languageChanged: languageChanged);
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
  /// the reply directive's switch notice). Null detections change
  /// nothing.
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
  /// language switch (stop + fresh listen), in CALL MODE: the mic
  /// re-arms itself after every platform session end until the call's
  /// hang-up (v1.60.0's continuous line). Failure keeps the previous
  /// locale; recognition continues either way.
  ///
  /// v1.66.0 — every session also carries the configured SILENCE
  /// THRESHOLD ([AppSettings.voiceSilenceSeconds]): after that long
  /// with no new recognized words the plugin ends the session and the
  /// words collected so far arrive as ONE settled final — the sentence
  /// the call processes — and the re-arm loop keeps the line open for
  /// the next utterance. The setting is read per listen, so a change in
  /// Settings rides the next call (or the next language switch).
  Future<void> _listenIn(String localeCode) async {
    final AppSettings settings = _settings();
    try {
      await ref
          .read(voiceSttServiceProvider)
          .listen(
            localeCode: localeCode,
            autoRestart: true,
            pauseFor: Duration(
              milliseconds:
                  (clampVoiceSilenceSeconds(settings.voiceSilenceSeconds) *
                          1000)
                      .round(),
            ),
            onPartial: _onPartial,
            onFinal: _onFinal,
            onError: _onSttError,
          );
    } catch (_) {
      // Recognition keeps running in its previous locale.
    }
  }

  // ── the chat turn (v1.59.0 chat-anchored path) ────────────────────────

  /// Sends one (refined) utterance through the OPEN CHAT and speaks the
  /// chat's own reply. The user message, the agent's streamed answer and
  /// any tool/module output all land in the chat on screen exactly like
  /// a typed turn — the voice call only adds the ears and the mouth.
  Future<void> _runChatTurn(
    _VoiceTurn turn, {
    required bool languageChanged,
  }) async {
    final AppSettings settings = _settings();
    String text = turn.text;
    bool refined = turn.refined;
    if (settings.voiceAiProcessing && !refined) {
      // v1.71.0 — the refine is a nicety, never a gate: a stalled or
      // failed refinement used to DROP the spoken turn (or wedge the
      // queue — no timeout existed). Cap it and fall back to the raw
      // transcript so the user's words always go through.
      try {
        text = await _refineWithAi(turn.text)
            .timeout(const Duration(seconds: 12));
        refined = true;
      } catch (_) {
        text = turn.text; // raw transcript — better late+canned than lost
      }
    }
    // The call may have ended (or restarted) while the refinement was
    // in flight — a stale turn abandons here and never re-queues.
    if (_stale(turn)) return;
    // A typed turn (or a history load) still running: WAIT — the chat
    // pipeline is single-run per session, and queuing in front of it is
    // exactly what a spoken message is allowed to do.
    final bool idle = await _awaitChatIdle();
    if (_stale(turn)) return;
    if (!idle) {
      // v1.62.0 — a spoken instruction is NEVER dropped: the agent is
      // still working past the patience cap, so the utterance goes
      // back to the HEAD of the queue (its refinement preserved) and
      // the turn releases — the pump re-runs it, it busy-waits again,
      // and the moment the agent's run ends the instruction lands,
      // exactly like a typed prompt that had to wait its turn. The
      // panel keeps showing Listening: the line is open, the queue is
      // the multitasking.
      _pendingTurns.insert(
        0,
        _VoiceTurn(
          text,
          refined: refined,
          languageChanged: languageChanged,
          epoch: turn.epoch,
        ),
      );
      _update(
        (VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.listening),
      );
      return;
    }
    final String directive = voiceReplyDirective(
      userLanguage: state.userLanguage ?? _initialMicLocale(),
      responseLanguage: state.pinnedLanguage ?? _settingsResponseCode(),
      translationTarget: state.translationTarget,
      languageChanged: languageChanged,
    );
    _update((VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.thinking));
    // v1.71.0 — the in-flight turn is DISPATCHED from here on: later
    // cumulative re-deliveries are genuinely new words, not extensions
    // of this one (see _onFinal).
    _inFlightDispatched = true;
    final ChatState chatBefore = ref.read(chatControllerProvider);
    final int messagesBefore = chatBefore.messages.length;
    // v1.59.2 — the send future itself drags the run's persistence IO;
    // the call therefore DISPATCHES it un-awaited and watches the chat
    // STATE stream for this turn's outcome (deterministic in both the
    // app and the test zone). The user message, streamed reply and any
    // tool/module output land in the open chat exactly like a typed send.
    unawaited(
      ref
          .read(chatControllerProvider.notifier)
          .send(text, voiceDirective: directive)
          .catchError((Object _) {}),
    );
    await _awaitTurnOutcome(
      messagesBefore,
      chatBefore.sessionId,
      epoch: turn.epoch,
    );
    // The reply is in the chat regardless of what follows; the call
    // only decides whether it is also SPOKEN — and a turn whose call
    // died (or restarted) mid-run never gets to speak into the new
    // one.
    if (_stale(turn)) return;
    final ChatState chatAfter = ref.read(chatControllerProvider);
    if (chatBefore.sessionId != null &&
        chatAfter.sessionId != chatBefore.sessionId) {
      // The user switched chats mid-turn: the reply is not on screen,
      // speaking it here would be talking over the wrong conversation.
      _update(
        (VoiceCallState s) => s.copyWith(phase: VoiceCallPhase.listening),
      );
      return;
    }
    final String? reply = _replyOf(chatAfter, fromIndex: messagesBefore);
    if (reply == null) {
      // The run produced no answer (module command turn, or the chat
      // refused it — the chat surface its own error on screen).
      _update(
        (VoiceCallState s) =>
            s.copyWith(phase: VoiceCallPhase.listening, error: chatAfter.error),
      );
      return;
    }
    _update((VoiceCallState s) => s.copyWith(lastReply: reply, error: null));
    await _speakReply(reply);
  }

  /// The last assistant reply appended to [chat] at or after
  /// [fromIndex] — the answer THIS turn produced. Module outputs
  /// (moduleName set) are infrastructure, not the agent's voice; empty
  /// assistant bubbles are skipped. Null = this turn spoke no answer.
  String? _replyOf(ChatState chat, {required int fromIndex}) {
    for (int i = chat.messages.length - 1; i >= fromIndex; i--) {
      final ChatMessage message = chat.messages[i];
      if (message.role != Role.assistant) continue;
      if (message.moduleName != null) continue;
      final String content = message.content.trim();
      if (content.isNotEmpty) return content;
    }
    return null;
  }

  /// True once the displayed chat is free to accept a new send (no run
  /// in flight, no history load). EVENT-DRIVEN: the chat state stream
  /// releases the waiter the moment the busy chat frees up — no polling
  /// loop, no timer churn while waiting — with a 3-minute fallback cap.
  ///
  /// v1.62.0 — the cap now COMPLETES the waiter instead of probing once
  /// and going quiet: a run whose state stream never changes again (a
  /// hung transport, a stuck tool) used to park the voice turn FOREVER
  /// with the in-flight flag held — the call stopped processing
  /// anything. Now the cap fires and the caller re-queues the utterance
  /// (see [_runChatTurn]) and retries with fresh patience: the line
  /// stays honest while the user's stop/force-stop frees the chat.
  Future<bool> _awaitChatIdle() async {
    bool busy(ChatState chat) => chat.isRunning || chat.isLoading;
    if (!busy(ref.read(chatControllerProvider))) return true;
    final Completer<void> free = Completer<void>();
    void probe(ChatState chat) {
      if (!busy(chat) && !free.isCompleted) free.complete();
    }

    _chatProbes.add(probe);
    final Timer cap = Timer(const Duration(minutes: 3), () {
      if (!free.isCompleted) free.complete();
    });
    try {
      await free.future;
      return !busy(ref.read(chatControllerProvider));
    } finally {
      _chatProbes.remove(probe);
      cap.cancel();
    }
  }

  /// Waits for the just-dispatched chat turn to reach a speakable
  /// outcome, purely from the displayed chat's STATE stream:
  ///
  ///  * the displayed session moved on (the user switched chats),
  ///  * the run finished and THIS turn appended an answer, or
  ///  * the chat went idle with messages appended but no answer
  ///    (a refused / module-command / setup-queued turn).
  ///
  /// A send that never took off at all (idle, nothing appended) falls
  /// out via the 15-second cap; a run that never settles via the
  /// 5-minute one. The short cap only fires on an IDLE chat — an
  /// in-flight run is always given its own completion — while the
  /// long cap fires regardless (v1.62.0). A dead call (hang-up or a
  /// restart's epoch bump) completes the waiter immediately so the
  /// stale turn abandons at its next checkpoint.
  Future<void> _awaitTurnOutcome(
    int fromIndex,
    String? sessionIdBefore, {
    required int epoch,
  }) async {
    bool deadCall() =>
        epoch != _callEpoch || state.phase == VoiceCallPhase.ended;
    bool turnDone(ChatState chat) {
      if (sessionIdBefore != null && chat.sessionId != sessionIdBefore) {
        return true;
      }
      if (chat.isRunning || chat.isLoading) return false;
      // Idle: anything appended marks the turn's end state (answer,
      // module output, queued message). Idle with NOTHING appended is
      // a send that has not taken off yet — keep waiting.
      return chat.messages.length > fromIndex;
    }

    final Completer<void> done = Completer<void>();
    void probe(ChatState chat) {
      if (done.isCompleted) return;
      if (turnDone(chat) || deadCall()) {
        done.complete();
      }
    }

    // The send may have synchronously landed its user message already.
    probe(ref.read(chatControllerProvider));
    if (done.isCompleted) return;
    // Cap callback: never cuts into an in-flight run; an idle chat that
    // reached the cap means the send never took off (or the run never
    // settled) — the caller reads the state as-is.
    void capCheck() {
      final ChatState chat = ref.read(chatControllerProvider);
      if (chat.isRunning || chat.isLoading) return;
      if (!done.isCompleted) done.complete();
    }

    _chatProbes.add(probe);
    final Timer shortCap = Timer(const Duration(seconds: 15), capCheck);
    // v1.62.0 — the long cap COMPLETES the waiter UNCONDITIONALLY: a
    // run that never settles (a wedged transport, a stuck tool) used
    // to park this wait forever with the turn in flight — the queue
    // behind it wedged too. Now the outcome reads the state as-is and
    // the queue keeps living (the next queued turn busy-waits its own
    // patience while the user's stop/force-stop frees the run for
    // good).
    final Timer longCap = Timer(const Duration(minutes: 5), () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await done.future;
    } finally {
      _chatProbes.remove(probe);
      shortCap.cancel();
      longCap.cancel();
    }
  }

  /// v1.59.0 AI-assisted processing: one provider call that cleans the
  /// raw recognizer transcript — fillers, punctuation, mis-hearings —
  /// before the utterance lands in the chat. Throws bubble to
  /// [_runTurnGuarded]; a successful-but-empty answer keeps the raw
  /// transcript.
  Future<String> _refineWithAi(String transcript) async {
    final AppSettings settings = _settings();
    final LlmConfig config = LlmConfig(
      baseUrl: settings.baseUrl,
      apiKey: settings.apiKey,
      model: settings.model,
      engine: settings.engine,
    );
    final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[
      <String, dynamic>{
        'role': 'system',
        'content': voiceTranscriptRefinePrompt(
          userLanguage: state.userLanguage ?? _initialMicLocale(),
        ),
      },
      <String, dynamic>{'role': 'user', 'content': transcript},
    ];
    final AssistantTurn turn = await ref
        .read(llmClientProvider)
        .complete(config: config, messages: messages);
    final String refined = _stripWrappingQuotes(turn.content.trim());
    return refined.isEmpty ? transcript : refined;
  }

  /// Models love to wrap their whole answer in quotes; the refine
  /// contract forbids it, so this only strips a SYMMETRIC pair around
  /// the whole text and keeps any quotes the user actually said.
  String _stripWrappingQuotes(String text) {
    if (text.length < 2) return text;
    final String first = text[0];
    final String last = text[text.length - 1];
    if ((first == '"' || first == '\'') && first == last) {
      return text.substring(1, text.length - 1).trim();
    }
    return text;
  }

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
      // v1.62.0 — never resurrect an ended call: the hang-up may have
      // landed while the support probe was in flight.
      if (state.phase == VoiceCallPhase.ended) return;
      _update(
        (VoiceCallState s) => s.copyWith(
          ttsSupported: false,
          error: strings.voiceCallUnsupportedTts(_nameOf(baseCode)),
          phase: VoiceCallPhase.listening,
        ),
      );
      return;
    }
    if (state.phase == VoiceCallPhase.ended) return;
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
    if (state.phase == VoiceCallPhase.ended) return;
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
    // v1.71.0 — the echo tail window must cover the recognizer's flush
    // delay, which is the configured SILENCE THRESHOLD after the last
    // echo partial: a fixed 2 s window let the echo final slip past at
    // any threshold ≥ 2.5 s (the self-talk spiral).
    final int silenceMs =
        (clampVoiceSilenceSeconds(settings.voiceSilenceSeconds) * 1000).round();
    _echoGuard.setTailWindow(Duration(milliseconds: 2000 + silenceMs));
    // The mic stays open through the utterance (barge-in needs ears),
    // so the shield must know exactly what the speaker is putting
    // out while it puts it out.
    _echoGuard.beganSpeaking(text);
    // v1.62.0 — the cut completer: a barge-in (or the hang-up) releases
    // the awaiting turn IMMEDIATELY, even on an engine whose speak()
    // future never settles after a stop — the turn loop can never
    // wedge mid-utterance waiting on a dead engine promise.
    final Completer<void> cut = _speechCut = Completer<void>();
    // v1.71.0 — speak() can HANG without barge-in ever coming (engine
    // crash mid-utterance): the cap releases the loop after 90 s and
    // the call continues instead of freezing in `speaking` forever.
    final Timer speakCap = Timer(const Duration(seconds: 90), () {
      if (!cut.isCompleted) {
        cut.complete();
      }
    });
    try {
      await Future.any(<Future<void>>[
        tts.speak(
          text,
          baseCode: baseCode,
          voiceName: voice.isEmpty ? null : voice,
          rate: rate,
        ),
        cut.future,
      ]);
    } catch (e) {
      // v1.71.0 — a mid-call TTS death used to be swallowed by an empty
      // catch ("goes on muted"): surface it so the user knows why the
      // line went quiet instead of guessing.
      if (state.phase != VoiceCallPhase.ended) {
        _update(
          (VoiceCallState s) => s.copyWith(error: _strings().voiceTtsFailed),
        );
      }
    } finally {
      speakCap.cancel();
      _echoGuard.finishedSpeaking();
      if (_speechCut == cut) {
        _speechCut = null;
      }
    }
  }

  /// Back to listening after a turn; a one-shot translation target is
  /// consumed by the reply it rode on. v1.62.0 — a turn that finished
  /// over a DEAD call must never resurrect the ended phase (the
  /// panel would pop back open after the hang-up).
  void _finishTurn() {
    if (state.phase == VoiceCallPhase.ended) return;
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
  /// v1.62.0 — also fires the cut completer, so the turn awaiting the
  /// utterance unwinds NOW (see [_speakUtterance]) instead of parking
  /// on an engine promise that may never settle.
  void _cutSpeech() {
    // What is cut stops being spoken NOW — the shield's tail window
    // starts here, not at the engine's own convenience.
    _echoGuard.finishedSpeaking();
    final Completer<void>? cut = _speechCut;
    _speechCut = null;
    if (cut != null && !cut.isCompleted) {
      cut.complete();
    }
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
  /// for), then the APP language when the registry knows it (an
  /// Indonesian-speaking user's first utterance must be heard by the
  /// Indonesian recognizer, not parsed as garbage English), then
  /// English — the detector steers from there.
  String _initialMicLocale() {
    final String? pinned = _settingsResponseCode();
    if (pinned != null) return pinned;
    final String app = _settings().languageCode.trim().toLowerCase();
    if (app.isNotEmpty && isKnownVoiceLanguage(app)) return app;
    return 'en';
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

/// The chat-page panel watches this; the entry toggle (home shell app
/// bar) reads `.notifier` and calls [VoiceCallController.start] /
/// [VoiceCallController.end].
final voiceCallControllerProvider =
    NotifierProvider<VoiceCallController, VoiceCallState>(
      VoiceCallController.new,
    );

/// v1.62.0 — one queued spoken prompt. [refined] marks an utterance
/// that already went through AI-assisted processing (a busy-chat
/// re-queue never refines the same words twice, and a refined turn
/// skips the command/observation passes its raw form already had);
/// [languageChanged] carries the first-detection flag across such a
/// re-queue so the reply directive still gets it right; [epoch] is
/// the call generation that queued the turn — the hang-up (or a
/// restart) stales every turn of the ended call so it can never
/// re-queue, re-send or speak into the next one.
class _VoiceTurn {
  const _VoiceTurn(
    this.text, {
    this.refined = false,
    this.languageChanged = false,
    this.epoch = 0,
  });

  /// The (possibly refined) prompt text, exactly what a typed message
  /// of the same words would be.
  final String text;

  /// True when AI processing already ran for this text.
  final bool refined;

  /// True when the utterance flipped the effective user language.
  final bool languageChanged;

  /// The call generation this turn belongs to (see
  /// [VoiceCallController._stale]).
  final int epoch;
}
