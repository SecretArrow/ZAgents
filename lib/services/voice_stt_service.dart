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
///   heartbeat of an open line) schedules ONE re-listen [rearmGap]
///   later, same locale, same callbacks — the turn loop never notices
///   the platform cycling underneath;
/// * a re-listen the platform refuses counts against [_rearmBudget];
///   five consecutive refusals disarm the loop and surface
///   'error_listening_failed' (the CALL stays up — only the hang-up
///   button ends it; the panel shows the error line);
/// * a `listening` status observed AFTER a re-arm was scheduled proves
///   a session came up on its own, and the pending re-arm aborts — the
///   race shield that keeps one mic and one session, no churn loops;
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
  }) : _engine = engine ?? SpeechToText(),
       _ownWatch = Stopwatch() {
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
  /// before it gives up (and says so once) — transient engine refusals
  /// self-heal, a revoked permission stops the churn.
  static const int _rearmBudget = 5;

  bool? _ready;
  Future<bool>? _pendingReady;

  bool _listening = false;
  bool _callMode = false;
  int _generation = 0;
  int _refusedRears = 0;
  String? _activeLocaleId;
  Timer? _rearmTimer;
  int _lastListeningMicros = -1;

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
  Future<void> listen({
    required String localeCode,
    required void Function(String text) onPartial,
    required void Function(String text) onFinal,
    void Function(String error)? onError,
    void Function()? onSoundLevel,
    bool autoRestart = false,
  }) async {
    final String resolved = _sttLocaleFor(localeCode);
    // Wire the callers FIRST: every failure path below (including the
    // not-ready bail-out) must be able to reach onError.
    _onPartial = onPartial;
    _onFinal = onFinal;
    _onError = onError;
    _onSoundLevel = onSoundLevel;
    if (_listening && resolved == _activeLocaleId) {
      return;
    }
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
  /// re-armed session is byte-identical to the first one.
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
  void _scheduleRearm(int generation) {
    if (!_callMode || generation != _generation) return;
    final int scheduledAt = _now();
    _rearmTimer?.cancel();
    _rearmTimer = Timer(rearmGap, () {
      _rearmTimer = null;
      if (!_callMode || generation != _generation) return;
      if (_lastListeningMicros > scheduledAt) return;
      unawaited(_rearm(generation));
    });
  }

  /// The re-listen itself: same locale, same callbacks. A session the
  /// call stopped mid-arm is torn down; a refusal feeds the budget.
  Future<void> _rearm(int generation) async {
    if (!_callMode || generation != _generation) return;
    final String? locale = _activeLocaleId;
    if (locale == null) return;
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
    } catch (_) {
      if (generation != _generation || !_callMode) return;
      _refuseRearm(generation);
    }
  }

  /// One more refusal for the ledger: past the budget the loop disarms
  /// and reports 'error_listening_failed' once.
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
    _listening = false;
    _activeLocaleId = null;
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
    final String words = result.recognizedWords;
    if (result.finalResult) {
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
      case SpeechToText.notListeningStatus:
        // Microphone closed but the final flush may still arrive —
        // only done/error/stop truly end the session for the UI.
        _listening = false;
      case SpeechToText.doneStatus:
        _listening = false;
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
    if (_callMode) {
      // error_no_match / error_speech_timeout are the silence
      // heartbeat of an open call line; every dead session gets the
      // same treatment — the mic comes back.
      _scheduleRearm(_generation);
    }
    _notifyError(error.errorMsg);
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
