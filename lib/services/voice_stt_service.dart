import 'dart:async' show Timer, unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'voice_languages.dart';

/// v1.60.0 — streaming multilingual STT for the voice call, wrapping
/// package:speech_to_text with per-turn locale steering AND a
/// continuous-call mode.
///
/// [SpeechService] stays the dictation wrapper for the chat composer
/// (one locale, accumulated text, `onEnd` bookkeeping). THIS service is
/// the call recognizer — and on Android the platform ENDS a dictation
/// session after every settled utterance, soft error and timeout, so a
/// recognizer that is trusted verbatim goes deaf after the first
/// utterance of a call (exactly the "one-shot, not a call" behavior).
/// [listen]'s `autoRestart` — the call mode — makes the mic permanent:
///
/// * every terminal event (the `done` status, any recognizer error —
///   `error_no_match` / `error_speech_timeout` are the silence
///   heartbeat of an open line — and v1.62.0 also a `notListening`
///   that outlives its `done`, which some OEM recognizers never send)
///   schedules ONE re-listen later, same locale, same callbacks — the
///   turn loop never notices the platform cycling underneath;
/// * v1.62.0 — a re-listen the platform refuses enters a BACKOFF
///   LADDER: retry k waits `rearmGap * 2^k` (300ms, 600ms, 1.2s, 2.4s,
///   4.8s), so a slow recognizer teardown (the old fixed 300ms budget
///   burned all five retries in 1.5s and the line went permanently
///   deaf — the "only listens once" bug) now gets ~9s of patience.
///   The ladder RESETS on every successful re-listen and on every
///   settled final (a producing session is a healthy session);
///   [_rearmBudget] consecutive refusals still disarm the loop and
///   surface 'error_listening_failed' (the CALL stays up — only the
///   hang-up button ends it; the panel shows the error line);
/// * v1.62.0 — a PERMISSION error (`error_permission`,
///   `error_insufficient_permissions`) disarms the loop IMMEDIATELY
///   and forever (the OS revoked the mic — retry churn would be
///   noise) and reports the error name verbatim;
/// * a `listening` status observed AFTER a re-arm was scheduled proves
///   a session came up on its own, and the pending re-arm aborts — the
///   race shield that keeps one mic and one session, no churn loops
///   (v1.62.0: the shield is re-checked INSIDE the re-listen itself,
///   so a session born between the timer firing and the engine call
///   is respected too);
/// * [stop] disarms the loop outright (pending re-arms die with the
///   generation they captured), so an explicit stop is the only thing
///   that ends the mic in call mode.
///
/// Locale steering: [listen]'s `localeCode` is a registry base code
/// ('id', 'zh', ...) and resolves through [voiceLanguageByCode] to that
/// row's [VoiceLanguage.sttLocale] (the plugin's own id form, e.g.
/// 'id_ID', 'zh_CN_#Hans'); an unknown code falls back to 'en_US'.
/// Calling [listen] again while listening with the SAME resolved locale
/// is a silent no-op (the plugin cannot stack listeners); with a
/// DIFFERENT locale it performs the live language switch the only way
/// the plugin allows: [stop] + a fresh [listen] — and the re-arm loop
/// continues in the NEW locale.
///
/// v1.66.0 — the SILENCE SENTENCE: [listen]'s `pauseFor` (the call
/// passes the user's configured silence-threshold setting) rides the
/// plugin's own endpointing — on Android it is the recognizer intent's
/// `EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS`, and the
/// plugin's Dart layer stops the session itself when no NEW result
/// arrives for that long (partial or final). The stop flushes the
/// accumulated words as ONE settled final (a stubborn platform's flush
/// is covered by the plugin's finalTimeout promotion of the last
/// partial), so the sentence the user spoke up to the silence is
/// exactly the sentence the call processes — and the re-arm loop has
/// the mic back, listening for the next utterance. Without it the
/// utterance's end is the platform's own mood: sometimes 1s, sometimes
/// never until the session hard-times-out, which is the "it heard me
/// but never answered" drift the silence threshold exists to pin.
///
/// Errors are reported through [listen]'s `onError` as the channel
/// error name ('error_network_timeout', ...) or the thrown exception's
/// message, and NEVER re-thrown out of [listen] or [stop].
///
/// [isListening] mirrors the session state from the plugin's status
/// callbacks: true from [listen] until [stop], the `notListening`/
/// `done` statuses or an error — in call mode the re-arm restores it
/// within [rearmGap].
class VoiceSttService {
  VoiceSttService({
    SpeechToText? engine,
    this.rearmGap = const Duration(milliseconds: 300),
    int Function()? nowMicros,
    bool enableSilenceWatchdog = true,
  }) : _engine = engine ?? SpeechToText(),
       _ownWatch = Stopwatch(),
       _silenceWatchdogEnabled = enableSilenceWatchdog {
    _ownWatch.start();
    _nowMicros = nowMicros;
  }

  final SpeechToText _engine;

  /// Gap between a session ending and the re-listen that keeps the call
  /// mic alive. Injectable so tests can drive it deterministically.
  final Duration rearmGap;

  /// Monotonic microsecond clock for the re-arm race shields.
  final Stopwatch _ownWatch;
  late final int Function()? _nowMicros;

  /// How many consecutive refused re-listens the call loop tolerates
  /// before it gives up (and says so once) — with the v1.62.0 backoff
  /// ladder the five retries stretch across ~9s instead of 1.5s, so a
  /// slow recognizer teardown self-heals and only a truly dead engine
  /// (a revoked permission disarms instantly instead) ever reaches
  /// the verdict.
  static const int _rearmBudget = 5;

  bool? _ready;
  Future<bool>? _pendingReady;

  bool _listening = false;
  bool _callMode = false;
  int _generation = 0;
  int _refusedRears = 0;
  String? _activeLocaleId;

  /// v1.66.0 — the silence-threshold duration carried into every
  /// session's listen options (see [listen]); null restores the
  /// plugin's default endpointing.
  Duration? _pauseFor;
  Timer? _rearmTimer;
  int _lastListeningMicros = -1;

  /// v1.69.6 — the Dart-side SILENCE WATCHDOG (see [_armSilenceWatchdog]):
  /// the plugin's `pauseFor` endpointing is trusted but verified — this
  /// timer, reset on every partial/final result, ends a session whose
  /// platform ignored the threshold, so the sentence still lands as one
  /// settled final and the re-arm loop continues.
  Timer? _silenceWatchdog;

  /// v1.69.6 — tests disable the watchdog: a fake-async widget test
  /// that ends mid-call would otherwise fail on the armed 2 s timer.
  /// Production always keeps it on.
  final bool _silenceWatchdogEnabled;

  /// True while the watchdog's own engine stop is in flight, so the
  /// final flush that stop produces cannot re-arm the watchdog against
  /// a session that is already ending.
  bool _silenceStopInFlight = false;

  void Function(String text)? _onPartial;
  void Function(String text)? _onFinal;
  void Function(String error)? _onError;
  void Function()? _onSoundLevel;

  /// True while a call session started by [listen] is running; false
  /// once [stop] is called, the platform reports `notListening`/`done`,
  /// or the session fails. In call mode the re-arm loop restores it.
  bool get isListening => _listening;

  /// Initializes the engine (permission prompt included) and checks the
  /// microphone permission. A SUCCESS is cached forever; a FAILURE is
  /// NOT — a later call re-probes, so a mic denied once (or an engine
  /// that was busy) recovers the next time the user asks for a call
  /// instead of needing an app restart.
  Future<bool> isReady() {
    final bool? cached = _ready;
    if (cached != null) {
      return Future<bool>.value(cached);
    }
    return _pendingReady ??= _initialize().whenComplete(() {
      _pendingReady = null;
    });
  }

  /// The base codes of every registry language the installed engine
  /// advertises: the plugin's `locales()` list intersected with the
  /// registry through [voiceLanguageByEngineLocale] (tolerant of stt id
  /// forms like 'id_ID', 'zh_CN_#Hans'). An empty set means the engine
  /// is dead, not initialized, or answers nothing the registry knows.
  Future<Set<String>> availableLanguageCodes() async {
    try {
      final List<LocaleName> engineLocales = await _engine.locales();
      final Set<String> codes = <String>{};
      for (final LocaleName locale in engineLocales) {
        final VoiceLanguage? row = voiceLanguageByEngineLocale(locale.localeId);
        if (row != null) codes.add(row.code);
      }
      return codes;
    } catch (_) {
      return const <String>{};
    }
  }

  /// Starts listening in [localeCode]'s language.
  ///
  /// [autoRestart] is the CALL mode: the mic re-arms itself after every
  /// platform session end (utterance, silence timeout, error) until
  /// [stop] — a two-way call line that only the hang-up closes. The
  /// default (false) keeps the one-shot behavior for anything else.
  ///
  /// [onPartial] receives the provisional words, [onFinal] the settled
  /// transcript, [onError] channel error names / messages — nothing is
  /// ever thrown out of here.
  ///
  /// v1.66.0 — [pauseFor] is the SILENCE THRESHOLD: after that long
  /// with no new recognized words the session ends and the words
  /// collected so far are flushed as one settled final (the call's
  /// configured sentence-break). It rides every session this listen
  /// starts, re-arms included, until the next [listen] replaces it.
  Future<void> listen({
    required String localeCode,
    required void Function(String text) onPartial,
    required void Function(String text) onFinal,
    void Function(String error)? onError,
    void Function()? onSoundLevel,
    bool autoRestart = false,
    Duration? pauseFor,
  }) async {
    final String resolved = _sttLocaleFor(localeCode);
    // Wire the callers FIRST: every failure path below (including the
    // not-ready bail-out) must be able to reach onError.
    _onPartial = onPartial;
    _onFinal = onFinal;
    _onError = onError;
    _onSoundLevel = onSoundLevel;
    _pauseFor = pauseFor;
    if (_listening && resolved == _activeLocaleId) {
      return;
    }
    // v1.69.6 — re-claim the plugin's callback routing BEFORE the fresh
    // session (see [_reclaimChannel]): a composer dictation that
    // initialized after this service's ready probe was cached owns the
    // plugin's single status/error channel, and the call would go deaf
    // after its first utterance (no done/notListening/error events ever
    // reach the re-arm loop). Skipped while already listening in the
    // same locale (the return above) — a live session is never touched.
    await _reclaimChannel();
    final bool ready = await isReady();
    if (!ready) {
      _notifyError('error_not_initialized');
      return;
    }
    if (_listening) {
      // Live language switch: stop + start is the plugin's own
      // contract for changing the localeId mid-recognition.
      await stop();
    }
    await _startSession(resolved, callMode: autoRestart);
  }

  /// Stops the active session — and DISARMS the call loop: pending
  /// re-arms die with the generation they captured, so a call mic ends
  /// exactly here and nowhere else. A no-op when nothing is listening;
  /// the plugin may still flush one final into `onFinal`. A failing
  /// engine stop is reported through `onError`, never thrown.
  Future<void> stop() async {
    final bool wasListening = _listening;
    _disarm();
    if (!wasListening) return;
    try {
      await _engine.stop();
    } catch (error) {
      // The session is over for the UI regardless — but still tell it.
      _notifyError(_messageOf(error));
    }
  }

  // ── session machinery ──────────────────────────────────────────────

  /// One platform listening session — also the re-arm body, so a
  /// re-armed session is byte-identical to the first one (the silence
  /// threshold included: v1.66.0 rides every session the call starts).
  Future<void> _startSession(String resolved, {required bool callMode}) async {
    _rearmTimer?.cancel();
    _rearmTimer = null;
    final int generation = ++_generation;
    _callMode = callMode;
    _activeLocaleId = resolved;
    _listening = true;
    try {
      await _engine.listen(
        onResult: _onPlatformResult,
        onSoundLevelChange: _onSoundLevel == null
            ? null
            : _onPlatformSoundLevel,
        listenOptions: SpeechListenOptions(
          cancelOnError: true,
          partialResults: true,
          listenMode: ListenMode.dictation,
          localeId: resolved,
          pauseFor: _pauseFor,
        ),
      );
      // The call may have been stopped while the platform was arming.
      if (generation != _generation) {
        try {
          await _engine.stop();
        } catch (_) {
          // The call is over; a dead engine was never listening anyway.
        }
        return;
      }
      _refusedRears = 0;
      _silenceStopInFlight = false;
      _armSilenceWatchdog();
    } catch (error) {
      _listening = false;
      if (generation != _generation) {
        _activeLocaleId = null;
        return;
      }
      if (callMode) {
        // Transient refusal (engine busy): budget-guarded retry — the
        // locale STAYS, because it is exactly what the re-arm needs.
        // The budget's verdict is the ONLY error the loop reports for
        // itself.
        _refuseRearm(generation);
        return;
      }
      _activeLocaleId = null;
      _notifyError(_messageOf(error));
    }
  }

  /// Schedules the one re-listen that keeps the call line open.
  /// Single-flight: a newer terminal event replaces the older timer,
  /// and the timer aborts when the call ended (generation), or a
  /// session came up on its own AFTER the schedule (a `listening`
  /// status beat the gap — the mic is alive, nothing to re-arm).
  ///
  /// v1.62.0 — [gap] overrides the ladder step: the plain terminal
  /// events use the backoff gap, a `notListening` uses a slower one
  /// (some OEM recognizers end sessions with `notListening` and never
  /// deliver the `done` — the slower arm gives a stale status time to
  /// settle, and the race shield still aborts a wrongly armed timer).
  void _scheduleRearm(int generation, {Duration? gap}) {
    if (!_callMode || generation != _generation) return;
    final int scheduledAt = _now();
    _rearmTimer?.cancel();
    _rearmTimer = Timer(gap ?? _ladderGap(), () {
      _rearmTimer = null;
      if (!_callMode || generation != _generation) return;
      if (_lastListeningMicros > scheduledAt) return;
      unawaited(_rearm(generation, scheduledAt));
    });
  }

  /// v1.62.0 — the refusal backoff: retry k waits `rearmGap * 2^k`, so
  /// the five budget retries stretch across ~9.3s at the default gap
  /// instead of the flat 1.5s that went permanently deaf on slow
  /// devices. [_refusedRears] RESETS on every healthy event (a
  /// successful re-listen, a `listening` status, a settled final), so
  /// only CONSECUTIVE refusals count.
  Duration _ladderGap() {
    final int step = _refusedRears < 0
        ? 0
        : (_refusedRears > 16 ? 16 : _refusedRears);
    return rearmGap * (1 << step);
  }

  /// The re-listen itself: same locale, same callbacks. A session the
  /// call stopped mid-arm is torn down; a refusal feeds the ladder.
  /// v1.62.0 — the schedule's race shield is re-checked here too: a
  /// session that came up on its own between the timer firing and
  /// this engine call aborts the re-listen (one mic, one session).
  Future<void> _rearm(int generation, int scheduledAt) async {
    if (!_callMode || generation != _generation) return;
    if (_lastListeningMicros > scheduledAt) return;
    final String? locale = _activeLocaleId;
    if (locale == null) return;
    // v1.71.0 — re-claim the plugin's callback channel on EVERY re-arm:
    // a dictation that initialized while the call was live (or during
    // the just-ended session) owns the static channel, and without the
    // reclaim every subsequent re-arm session would receive zero
    // events — the deaf-line class. The await is race-checked right
    // after (same guards as the listen below).
    await _reclaimChannel();
    if (!_callMode || generation != _generation) return;
    if (_lastListeningMicros > scheduledAt) return;
    try {
      await _engine.listen(
        onResult: _onPlatformResult,
        onSoundLevelChange: _onSoundLevel == null
            ? null
            : _onPlatformSoundLevel,
        listenOptions: SpeechListenOptions(
          cancelOnError: true,
          partialResults: true,
          listenMode: ListenMode.dictation,
          localeId: locale,
          pauseFor: _pauseFor,
        ),
      );
      if (generation != _generation || !_callMode) {
        try {
          await _engine.stop();
        } catch (_) {
          // The call is over; the session dies with it.
        }
        return;
      }
      _listening = true;
      _refusedRears = 0;
      _silenceStopInFlight = false;
      _armSilenceWatchdog();
    } catch (_) {
      if (generation != _generation || !_callMode) return;
      _refuseRearm(generation);
    }
  }

  /// One more refusal for the ledger: past the budget the loop disarms
  /// and reports 'error_listening_failed' once. v1.62.0 — the next
  /// retry rides the LADDER (its gap doubles with every refusal), so
  /// a busy recognizer is given ~9s of patience before the verdict.
  void _refuseRearm(int generation) {
    _refusedRears++;
    if (_refusedRears >= _rearmBudget) {
      _disarm();
      _notifyError('error_listening_failed');
      return;
    }
    _scheduleRearm(generation);
  }

  /// Kills the call loop: pending re-arms, flags and mode all go.
  void _disarm() {
    _callMode = false;
    _generation++;
    _rearmTimer?.cancel();
    _rearmTimer = null;
    _cancelSilenceWatchdog();
    _silenceStopInFlight = false;
    _listening = false;
    _activeLocaleId = null;
  }

  /// v1.69.6 — (re)starts the SILENCE WATCHDOG: one timer, reset on
  /// every partial or final result, firing only while a CALL session is
  /// listening with a configured threshold ([_pauseFor]). A no-op in
  /// one-shot mode, without a threshold, or while the watchdog's own
  /// stop flush is in flight — that flush must not restart the very
  /// clock it just enforced.
  void _armSilenceWatchdog() {
    if (!_silenceWatchdogEnabled) return;
    _silenceWatchdog?.cancel();
    _silenceWatchdog = null;
    final Duration? pauseFor = _pauseFor;
    if (!_callMode || !_listening || pauseFor == null || _silenceStopInFlight) {
      return;
    }
    _silenceWatchdog = Timer(pauseFor, () {
      _silenceWatchdog = null;
      if (!_callMode || !_listening || _silenceStopInFlight) return;
      // The platform's own endpointing did not fire — end the sentence
      // ourselves: the engine stop flushes the accumulated words as ONE
      // settled final (the plugin's finalTimeout promotes a stubborn
      // last partial) and the terminal status re-arms the loop exactly
      // like the plugin's own stop would have.
      _silenceStopInFlight = true;
      unawaited(_stopEngineForSilence());
      // v1.71.0 — the stop's terminal status is what re-arms the loop,
      // but a wedged recognizer (or a stolen channel) never emits one:
      // _silenceStopInFlight would stay true and the line would go deaf
      // with isListening still true. Schedule a FALLBACK re-arm; the
      // single-flight replacement in _scheduleRearm plus the
      // _lastListeningMicros shield abort it the moment the terminal
      // status path re-arms first.
      _scheduleRearm(_generation, gap: rearmGap * 2);
    });
  }

  void _cancelSilenceWatchdog() {
    _silenceWatchdog?.cancel();
    _silenceWatchdog = null;
  }

  /// The watchdog's engine stop — failures stay quiet: the session is
  /// over for the loop regardless, and the terminal status (or a later
  /// re-arm refusal) owns what happens next.
  Future<void> _stopEngineForSilence() async {
    try {
      await _engine.stop();
    } catch (_) {
      // The platform already ended the session — nothing left to flush.
    }
  }

  int _now() => _nowMicros?.call() ?? _ownWatch.elapsedMicroseconds;

  // ── plugin plumbing ────────────────────────────────────────────────

  /// Resolves a base code to the registry row's stt locale; unknown or
  /// empty codes fall back to 'en_US' so recognition always receives a
  /// usable locale (documented fallback, mirrors [SpeechService]).
  String _sttLocaleFor(String localeCode) {
    final VoiceLanguage? row = voiceLanguageByCode(localeCode);
    return row?.sttLocale ?? 'en_US';
  }

  /// v1.69.6 — hands the plugin's callback routing back to THIS service.
  ///
  /// package:speech_to_text delivers status/error (and result) events
  /// through ONE static method-channel handler owned by whichever
  /// [SpeechToText] instance called `initialize()` LAST — the composer
  /// dictation ([SpeechService]) and this call recognizer each hold
  /// their own instance, so a dictation that initialized after this
  /// service's ready probe was cached steals every `done` /
  /// `notListening` / error event: the re-arm loop never hears a session
  /// end and the call goes deaf after its first utterance. Re-running
  /// `initialize` with this service's own callbacks right before a
  /// fresh [listen] re-registers the handler (idempotent at the platform
  /// level — the recognizer is already up and the permission already
  /// granted). Skipped on first use: [isReady]'s own initialize wires
  /// the same callbacks.
  Future<void> _reclaimChannel() async {
    if (_ready != true) return;
    try {
      await _engine.initialize(
        onError: _onPlatformError,
        onStatus: _onPlatformStatus,
      );
    } catch (_) {
      // The cached ready verdict stands — a truly dead engine surfaces
      // through the session machinery's onError as usual.
    }
  }

  Future<bool> _initialize() async {
    try {
      final bool ok = await _engine.initialize(
        onError: _onPlatformError,
        onStatus: _onPlatformStatus,
      );
      if (!ok) {
        return false;
      }
      if (!await _hasPermission()) {
        return false;
      }
      return _ready = true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _hasPermission() async {
    try {
      return await _engine.hasPermission;
    } catch (_) {
      // Probe unavailable on this platform — initialize already ran
      // the permission prompt, so its verdict stands.
      return true;
    }
  }

  void _onPlatformResult(SpeechRecognitionResult result) {
    // v1.69.6 — every new word (partial or final) pushes the silence
    // sentence further out; the watchdog only fires on a truly silent
    // session (see [_armSilenceWatchdog]).
    _armSilenceWatchdog();
    final String words = result.recognizedWords;
    if (result.finalResult) {
      // A settled final is proof the line is alive and producing —
      // v1.62.0: the refusal ladder resets here, so a session that
      // keeps delivering speech never burns its retry budget on the
      // platform's own teardown hiccups.
      _refusedRears = 0;
      final void Function(String text)? onFinal = _onFinal;
      if (onFinal != null) _runGuarded(() => onFinal(words));
    } else {
      final void Function(String text)? onPartial = _onPartial;
      if (onPartial != null) _runGuarded(() => onPartial(words));
    }
  }

  void _onPlatformSoundLevel(double level) {
    final void Function()? onSoundLevel = _onSoundLevel;
    if (onSoundLevel != null) _runGuarded(onSoundLevel);
  }

  void _onPlatformStatus(String status) {
    switch (status) {
      case SpeechToText.listeningStatus:
        _listening = true;
        _lastListeningMicros = _now();
        // A session that reports listening is a healthy session — the
        // v1.62.0 refusal ladder starts over with it.
        _refusedRears = 0;
        _silenceStopInFlight = false;
        _armSilenceWatchdog();
      case SpeechToText.notListeningStatus:
        // Microphone closed but the final flush may still arrive —
        // done/error/stop truly end the session for the UI. v1.62.0:
        // some OEM recognizers end a session with `notListening` and
        // NEVER deliver the `done` — the old loop waited forever and
        // the line went silently deaf ("sometimes it just stops
        // listening"). In call mode a `notListening` therefore gets
        // its own SLOWER re-arm; a `done` arriving anyway just
        // replaces the timer (single-flight), and the race shield
        // aborts a wrongly armed timer.
        _listening = false;
        _cancelSilenceWatchdog();
        if (_callMode) {
          _scheduleRearm(_generation, gap: rearmGap * 4);
        }
      case SpeechToText.doneStatus:
        _listening = false;
        _cancelSilenceWatchdog();
        // Android's dictation session ends here after EVERY settled
        // utterance — the re-arm is what makes the call continuous.
        if (_callMode) {
          _scheduleRearm(_generation);
        }
    }
  }

  void _onPlatformError(SpeechRecognitionError error) {
    // cancelOnError is on: the platform ends the session itself.
    _listening = false;
    _cancelSilenceWatchdog();
    // v1.62.0 — a revoked mic disarms the loop IMMEDIATELY: the OS
    // will refuse every re-listen until the user re-grants the
    // permission, so retry churn would only burn battery and hide
    // the real cause. The error name reaches the controller verbatim;
    // IT decides how the call ends.
    if (_isPermissionError(error.errorMsg)) {
      _disarm();
      _notifyError(error.errorMsg);
      return;
    }
    if (_callMode) {
      // error_no_match / error_speech_timeout are the silence
      // heartbeat of an open call line; every dead session gets the
      // same treatment — the mic comes back.
      _scheduleRearm(_generation);
    }
    _notifyError(error.errorMsg);
  }

  /// True for the permission-denied channel errors — the only ones
  /// that never self-heal, mirroring [SpeechService]'s mapping.
  bool _isPermissionError(String message) {
    return message == 'error_permission' ||
        message == 'error_insufficient_permissions';
  }

  void _notifyError(String message) {
    final void Function(String error)? onError = _onError;
    if (onError != null) _runGuarded(() => onError(message));
  }

  String _messageOf(Object error) {
    if (error is ListenFailedException) {
      return error.message ?? 'error_listen_failed';
    }
    return error.toString();
  }

  /// Runs a UI callback, swallowing its exceptions: a throwing call
  /// screen must not kill the platform channel handler.
  void _runGuarded(void Function() callback) {
    try {
      callback();
    } catch (_) {
      // Intentionally ignored — see doc comment.
    }
  }
}

/// v1.58.0 — the call recognizer for the voice-call panel. The
/// readiness probe runs lazily on first use — never at boot — mirroring
/// speechServiceProvider in di.dart (declared here so the dictation
/// service's owner file stays untouched).
final voiceSttServiceProvider = Provider<VoiceSttService>((ref) {
  return VoiceSttService();
});
