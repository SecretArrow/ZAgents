import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'voice_languages.dart';

/// v1.58.0 — streaming multilingual STT for the voice call, wrapping
/// package:speech_to_text with per-turn locale steering.
///
/// [SpeechService] stays the dictation wrapper for the chat composer
/// (one locale, accumulated text, `onEnd` bookkeeping). THIS service is
/// the call recognizer: it runs one listening session per turn in the
/// CURRENT call language and streams what the recognizer hears:
///
/// * **Partials** (`finalResult == false`) flow verbatim through
///   [listen]'s `onPartial` — the live caption of the turn.
/// * **Finals** (`finalResult == true`) flow through `onFinal` — the
///   settled transcript handed to the agent turn. The platform may
///   still deliver one final flush AFTER [stop]; it lands in `onFinal`
///   like any other final.
///
/// ### Locale steering
/// [listen]'s `localeCode` is a registry base code ('id', 'zh', ...) or
/// anything the caller guessed; it resolves through
/// [voiceLanguageByCode] to that row's [VoiceLanguage.sttLocale] (the
/// plugin's own id form, e.g. 'id_ID', 'zh_CN_#Hans'). An unknown code
/// falls back to 'en_US' — recognition always receives a usable locale.
/// Calling [listen] again while listening with the SAME resolved locale
/// is a silent no-op (the plugin cannot stack listeners); with a
/// DIFFERENT locale it performs the live language switch the only way
/// the plugin allows: [stop] + a fresh [listen].
///
/// ### Errors
/// Every plugin failure — recognizer error events, a listen that
/// refuses to start, a stop on a dead engine, an engine that never
/// initialized — is reported through [listen]'s `onError` as the
/// channel error name ('error_network_timeout', ...) or the thrown
/// exception's message, and NEVER re-thrown out of [listen] or [stop].
///
/// [isListening] mirrors the session state from the plugin's status
/// callbacks: true from [listen] until [stop], the `notListening`/
/// `done` statuses or an error.
class VoiceSttService {
  VoiceSttService({SpeechToText? engine}) : _engine = engine ?? SpeechToText();

  final SpeechToText _engine;

  bool? _ready;
  Future<bool>? _pendingReady;

  bool _listening = false;
  String? _activeLocaleId;

  void Function(String text)? _onPartial;
  void Function(String text)? _onFinal;
  void Function(String error)? _onError;
  void Function()? _onSoundLevel;

  /// True while a call session started by [listen] is running; false
  /// once [stop] is called, the platform reports `notListening`/`done`,
  /// or the session fails. Deliberately independent of the plugin's
  /// internal flag (mirrors [SpeechService.isListening]).
  bool get isListening => _listening;

  /// Initializes the engine (permission prompt included) and checks the
  /// microphone permission. Runs at most once per instance — later calls
  /// return the cached verdict, and concurrent callers share the same
  /// in-flight future. False when initialization fails or throws (dead
  /// engine / channel gone) or when the permission probe denies.
  Future<bool> isReady() {
    final bool? cached = _ready;
    if (cached != null) {
      return Future<bool>.value(cached);
    }
    return _pendingReady ??= _initialize();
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

  /// Starts listening for a turn in [localeCode]'s language.
  ///
  /// [onPartial] receives the provisional words as they stream,
  /// [onFinal] the settled transcript (see the class doc for the
  /// late-flush caveat). [onError] receives channel error names /
  /// messages — nothing is ever thrown out of here. [onSoundLevel] is
  /// reserved for future VU-meter UI; wired through but unused today.
  ///
  /// Same-locale re-listen while listening is a silent no-op; a
  /// different locale performs the stop+start language switch. When
  /// the engine is not [isReady] the session never starts and
  /// `onError` receives 'error_not_initialized'.
  Future<void> listen({
    required String localeCode,
    required void Function(String text) onPartial,
    required void Function(String text) onFinal,
    void Function(String error)? onError,
    void Function()? onSoundLevel,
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
    } catch (error) {
      // Engine refused to start — report instead of throwing.
      _listening = false;
      _activeLocaleId = null;
      _notifyError(_messageOf(error));
    }
  }

  /// Stops the active session (a no-op when nothing is listening; the
  /// plugin may still flush one final into `onFinal`). A failing
  /// engine stop is reported through `onError`, never thrown.
  Future<void> stop() async {
    if (!_listening) return;
    _listening = false;
    _activeLocaleId = null;
    try {
      await _engine.stop();
    } catch (error) {
      // The session is over for the UI regardless — but still tell it.
      _notifyError(_messageOf(error));
    }
  }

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
        return _ready = false;
      }
      return _ready = await _hasPermission();
    } catch (_) {
      return _ready = false;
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
      case SpeechToText.notListeningStatus:
        // Microphone closed but the final flush may still arrive —
        // only done/error/stop truly end the session for the UI.
        _listening = false;
      case SpeechToText.doneStatus:
        _listening = false;
    }
  }

  void _onPlatformError(SpeechRecognitionError error) {
    // cancelOnError is on: the platform ends the session itself.
    _listening = false;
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

/// v1.58.0 — the call recognizer for the voice-call screen. The
/// readiness probe runs lazily on first use — never at boot — mirroring
/// speechServiceProvider in di.dart (declared here so the dictation
/// service's owner file stays untouched).
final voiceSttServiceProvider = Provider<VoiceSttService>((ref) {
  return VoiceSttService();
});
