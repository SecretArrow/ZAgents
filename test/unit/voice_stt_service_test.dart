import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:zagents/services/voice_stt_service.dart';

/// Minimal fake implementing the public `SpeechToText` interface that
/// [VoiceSttService] uses — the exact mechanics of
/// speech_service_test.dart's fake: everything is driven synchronously
/// by the tests, no platform channels involved, and the tests replay
/// plugin events through the captured listeners.
class _FakeSpeechToText implements SpeechToText {
  _FakeSpeechToText({
    this.initResult = true,
    this.initThrows = false,
    this.permissionResult = true,
    this.localesThrow = false,
  });

  /// Value returned by [initialize] (when [initThrows] is false).
  /// Mutable: the re-probe test flips a dead mic into a live one.
  bool initResult;

  /// When true, [initialize] throws instead of returning [initResult].
  final bool initThrows;

  /// Value returned by the [hasPermission] probe.
  final bool permissionResult;

  /// When true, [locales] throws (a dead engine).
  final bool localesThrow;

  /// Scripted engine locale ids returned by [locales].
  List<LocaleName> localesResult = const <LocaleName>[];

  @override
  SpeechErrorListener? errorListener;
  @override
  SpeechStatusListener? statusListener;
  SpeechResultListener? resultListener;

  SpeechRecognitionError? lastEmittedError;
  String lastStatusValue = '';
  bool throwingListen = false;
  int initializeCalls = 0;
  int listenCalls = 0;
  int stopCalls = 0;
  final List<String?> listenLocaleIds = <String?>[];

  /// v1.66.0 — the pauseFor each [listen] call received in its options:
  /// the silence-threshold plumbing this suite pins.
  final List<Duration?> listenPauseFors = <Duration?>[];
  bool _listening = false;

  /// Test drivers that replay plugin events onto captured listeners.
  void emitResult(SpeechRecognitionResult result) =>
      resultListener?.call(result);

  void emitStatus(String status) {
    if (status == SpeechToText.listeningStatus) {
      _listening = true;
    } else if (status == SpeechToText.notListeningStatus ||
        status == SpeechToText.doneStatus) {
      _listening = false;
    }
    lastStatusValue = status;
    statusListener?.call(status);
  }

  void emitError(SpeechRecognitionError error) {
    lastEmittedError = error;
    errorListener?.call(error);
  }

  SpeechRecognitionResult resultOf(String words, bool finalResult) =>
      SpeechRecognitionResult(<SpeechRecognitionWords>[
        SpeechRecognitionWords(words, null, -1),
      ], finalResult ? ResultType.finalResult.value : ResultType.partial.value);

  // ---- SpeechToText interface -------------------------------

  @override
  SpeechPhraseAggregator? unexpectedPhraseAggregator;

  @override
  bool get hasRecognized => false;

  @override
  String get lastRecognizedWords => '';

  @override
  String get lastStatus => lastStatusValue;

  @override
  double get lastSoundLevel => 0;

  @override
  bool get isAvailable => initResult;

  @override
  bool get isListening => _listening;

  @override
  bool get isNotListening => !_listening;

  @override
  SpeechRecognitionError? get lastError => lastEmittedError;

  @override
  bool get hasError => lastEmittedError != null;

  @override
  Future<bool> get hasPermission async => permissionResult;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    dynamic debugLogging = false,
    Duration finalTimeout = const Duration(seconds: 2),
    List<SpeechConfigOption>? options,
  }) async {
    initializeCalls++;
    errorListener = onError;
    statusListener = onStatus;
    if (initThrows) {
      throw StateError('init crashed');
    }
    return initResult;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _listening = false;
  }

  @override
  Future<void> cancel() async {
    _listening = false;
  }

  @override
  Future<void> listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    dynamic cancelOnError = false,
    dynamic partialResults = true,
    dynamic onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    dynamic sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    listenCalls++;
    if (throwingListen) {
      throw ListenFailedException('listen failed');
    }
    resultListener = onResult;
    listenLocaleIds.add(listenOptions?.localeId ?? localeId);
    listenPauseFors.add(listenOptions?.pauseFor);
    _listening = true;
  }

  @override
  void changePauseFor(Duration pauseFor) {}

  @override
  Future<List<LocaleName>> locales() async {
    if (localesThrow) {
      throw StateError('locales crashed');
    }
    return localesResult;
  }

  @override
  Future<LocaleName?> systemLocale() async => null;
}

void main() {
  group('isReady', () {
    test(
      'true after initialize succeeds, and cached for later calls',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(engine: fake);

        expect(await service.isReady(), isTrue);
        expect(await service.isReady(), isTrue);
        expect(fake.initializeCalls, 1);
      },
    );

    test('false when the engine is dead (initialize throws)', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText(initThrows: true);
      final VoiceSttService service = VoiceSttService(engine: fake);

      expect(await service.isReady(), isFalse);
      expect(fake.initializeCalls, 1);
    });

    test('false when initialize reports no speech service', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText(initResult: false);
      final VoiceSttService service = VoiceSttService(engine: fake);

      expect(await service.isReady(), isFalse);
    });

    test('false when the permission probe denies', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText(permissionResult: false);
      final VoiceSttService service = VoiceSttService(engine: fake);

      expect(await service.isReady(), isFalse);
    });

    test(
      'v1.60.0: a FAILED probe is not cached — the mic recovers on retry',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText(initResult: false);
        final VoiceSttService service = VoiceSttService(engine: fake);

        expect(await service.isReady(), isFalse);

        // The permission was granted (or the engine came back) — the
        // next call must probe again, not replay the dead verdict.
        fake.initResult = true;
        expect(await service.isReady(), isTrue);
        expect(fake.initializeCalls, 2);
      },
    );
  });

  group('availableLanguageCodes', () {
    test('intersects the engine locale list with the registry', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      fake.localesResult = <LocaleName>[
        LocaleName('id_ID', 'Indonesian'),
        LocaleName('en_US', 'English'),
        LocaleName('zh_CN_#Hans', 'Chinese'),
        LocaleName('fr_FR', 'French'),
        LocaleName('xx_XX', 'Nowhere'),
      ];
      final VoiceSttService service = VoiceSttService(engine: fake);

      expect(await service.availableLanguageCodes(), <String>{
        'id',
        'en',
        'zh',
        'fr',
      });
    });

    test('empty when the engine is dead (locales throws)', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText(localesThrow: true);
      final VoiceSttService service = VoiceSttService(engine: fake);

      expect(await service.availableLanguageCodes(), isEmpty);
    });
  });

  group('listen locale steering', () {
    test(
      "listen('id') starts the engine with the registry stt locale",
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(engine: fake);
        await service.listen(
          localeCode: 'id',
          onPartial: (String text) {},
          onFinal: (String text) {},
        );

        expect(fake.listenCalls, 1);
        expect(fake.listenLocaleIds.single, 'id_ID');
      },
    );

    test('an unknown locale falls back to en_US', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'xx',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      expect(fake.listenLocaleIds.single, 'en_US');
    });

    test('the code lookup is case-insensitive', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'ID',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      expect(fake.listenLocaleIds.single, 'id_ID');
    });

    test('a same-locale re-listen is a silent no-op', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'id',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );
      await service.listen(
        localeCode: 'id',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      expect(service.isListening, isTrue);
      expect(fake.listenCalls, 1);
      expect(fake.stopCalls, 0);
    });

    test('a different locale restarts: stop then start', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'id',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      expect(fake.listenLocaleIds, <String?>['id_ID', 'en_US']);
      expect(fake.listenCalls, 2);
      expect(fake.stopCalls, 1);
      expect(service.isListening, isTrue);
    });
  });

  group('silence threshold plumbing (v1.66.0)', () {
    test('a listen with pauseFor carries it in the engine options', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'id',
        onPartial: (String text) {},
        onFinal: (String text) {},
        pauseFor: const Duration(seconds: 2),
      );

      expect(fake.listenPauseFors.single, const Duration(seconds: 2));
    });

    test(
      'a listen without pauseFor leaves the plugin default in place',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(engine: fake);
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: (String text) {},
        );

        expect(fake.listenPauseFors.single, isNull);
      },
    );

    test('a re-armed session keeps the silence threshold', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        autoRestart: true,
        pauseFor: const Duration(milliseconds: 3500),
      );

      // Android ends the session after the settled utterance; the
      // re-arm must ride the SAME configured sentence break.
      fake.emitStatus(SpeechToText.doneStatus);
      await _flushRears();

      expect(fake.listenCalls, 2);
      expect(fake.listenPauseFors, <Duration?>[
        const Duration(milliseconds: 3500),
        const Duration(milliseconds: 3500),
      ]);
    });

    test(
      'a fresh listen replaces the silence threshold for later re-arms',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(
          engine: fake,
          rearmGap: Duration.zero,
        );
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: (String text) {},
          autoRestart: true,
          pauseFor: const Duration(seconds: 2),
        );
        // A live language switch passes the (possibly changed) setting
        // again — the new value governs every session from here.
        await service.listen(
          localeCode: 'id',
          onPartial: (String text) {},
          onFinal: (String text) {},
          autoRestart: true,
          pauseFor: const Duration(seconds: 5),
        );
        fake.emitStatus(SpeechToText.doneStatus);
        await _flushRears();

        expect(fake.listenPauseFors, <Duration?>[
          const Duration(seconds: 2),
          const Duration(seconds: 5),
          const Duration(seconds: 5),
        ]);
      },
    );
  });

  group('result streaming', () {
    test('partials stream to onPartial, finals to onFinal', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      final List<String> partials = <String>[];
      final List<String> finals = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: partials.add,
        onFinal: finals.add,
      );

      fake.emitResult(fake.resultOf('hal', false));
      fake.emitResult(fake.resultOf('halo', false));
      fake.emitResult(fake.resultOf('halo dunia', true));

      expect(partials, <String>['hal', 'halo']);
      expect(finals, <String>['halo dunia']);
    });
  });

  group('error surfacing', () {
    test('a recognizer error reaches onError by channel name', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
      );

      fake.emitError(SpeechRecognitionError('error_network_timeout', true));

      expect(errors, <String>['error_network_timeout']);
      expect(service.isListening, isFalse);
    });

    test('a listen failure is funneled to onError, never thrown', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      fake.throwingListen = true;
      final VoiceSttService service = VoiceSttService(engine: fake);
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
      );

      expect(errors, <String>['listen failed']);
      expect(service.isListening, isFalse);
      expect(fake.listenCalls, 1);
    });

    test('listen on a dead engine reports error_not_initialized', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText(initThrows: true);
      final VoiceSttService service = VoiceSttService(engine: fake);
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
      );

      expect(errors, <String>['error_not_initialized']);
      expect(fake.listenCalls, 0);
      expect(service.isListening, isFalse);
    });
  });

  group('isListening lifecycle', () {
    test(
      'true after listen, false after stop; stop again is a no-op',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(engine: fake);
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: (String text) {},
        );
        expect(service.isListening, isTrue);

        await service.stop();
        expect(service.isListening, isFalse);
        expect(fake.stopCalls, 1);

        await service.stop();
        expect(service.isListening, isFalse);
        expect(fake.stopCalls, 1);
      },
    );

    test('the done status ends the session for the UI', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(engine: fake);
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      fake.emitStatus(SpeechToText.listeningStatus);
      expect(service.isListening, isTrue);

      fake.emitStatus(SpeechToText.doneStatus);
      expect(service.isListening, isFalse);
    });

    test('one-shot mode (autoRestart off) never re-arms', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
      );

      fake.emitStatus(SpeechToText.doneStatus);
      await _flushRears();

      expect(fake.listenCalls, 1);
      expect(service.isListening, isFalse);
    });
  });

  // v1.62.0 — the never-deaf hardening: permission errors disarm
  // instantly (no churn on a revoked mic), a `notListening` that
  // outlives its `done` still re-arms (OEM recognizers that never send
  // one), and the refusal ladder resets on every healthy event so
  // only CONSECUTIVE refusals count.
  group('auto-restart hardening (v1.62.0)', () {
    test(
      'a permission error disarms the loop immediately — no re-arm churn',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(
          engine: fake,
          rearmGap: Duration.zero,
        );
        final List<String> errors = <String>[];
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: (String text) {},
          onError: errors.add,
          autoRestart: true,
        );

        // The OS revoked the mic mid-call: the name surfaces verbatim
        // (the controller maps it to the permission note) and the
        // loop NEVER retries — not on the error, not on a later done.
        fake.emitError(SpeechRecognitionError('error_permission', true));
        await _flushRears();
        expect(errors, <String>['error_permission']);
        expect(service.isListening, isFalse);

        fake.emitStatus(SpeechToText.doneStatus);
        await _flushRears();
        expect(fake.listenCalls, 1);
      },
    );

    test('notListening without done still re-arms (OEM recognizers that '
        'never send done)', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        autoRestart: true,
      );

      // The old loop only re-armed on done/error: a session that
      // ends with notListening went SILENTLY deaf. The slower arm
      // still fires (a done arriving later would just replace it).
      fake.emitStatus(SpeechToText.listeningStatus);
      fake.emitStatus(SpeechToText.notListeningStatus);
      await _flushRears();

      expect(fake.listenCalls, 2);
      expect(service.isListening, isTrue);
    });

    test('a notListening-scheduled re-arm aborts when a session comes up on '
        'its own first (one mic, one session)', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      int clockMicros = 1000;
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
        nowMicros: () => clockMicros,
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        autoRestart: true,
      );

      // An OEM-style notListening schedules the slower re-arm…
      clockMicros = 2000;
      fake.emitStatus(SpeechToText.listeningStatus);
      fake.emitStatus(SpeechToText.notListeningStatus);
      // …and before it fires, the platform's own session comes up
      // (a late status from a fresh arm): the pending re-listen
      // aborts instead of stacking a second mic session.
      clockMicros = 3000;
      fake.emitStatus(SpeechToText.listeningStatus);
      await _flushRears();

      expect(fake.listenCalls, 1);
      expect(service.isListening, isTrue);
    });

    test('the refusal ladder resets on a healthy session — only '
        'CONSECUTIVE refusals disarm', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      fake.throwingListen = true;
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        // Real gaps, ladder-shaped: 10ms base, doubling per refusal.
        rearmGap: const Duration(milliseconds: 10),
      );
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
        autoRestart: true,
      );
      // Initial arm refused (attempt 1) → retry scheduled at 20ms.

      // The engine frees up BEFORE the retry ladder burns out: the
      // retry SUCCEEDS and the ladder resets.
      fake.throwingListen = false;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.listenCalls, 2);
      expect(service.isListening, isTrue);
      expect(errors, isEmpty);

      // A refusal storm follows: five CONSECUTIVE refusals are
      // needed to reach the verdict (cumulative counting would have
      // disarmed after four more, at cumulative 5).
      fake.throwingListen = true;
      fake.emitStatus(SpeechToText.doneStatus);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(fake.listenCalls, 7); // 2 healthy + the 5-refusal chain
      expect(errors, <String>['error_listening_failed']);
      expect(service.isListening, isFalse);
    });
  });

  // v1.60.0 — the call mode: Android ends a dictation session after
  // every settled utterance, silence timeout and error, so the call's
  // mic must re-arm ITSELF until the hang-up — a continuous two-way
  // line, never a one-shot dictation. All re-arms run with a zero gap
  // and are drained by the 20ms flush below.
  group('auto-restart (continuous call mode)', () {
    test(
      'done re-arms the mic — a second utterance still streams finals',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(
          engine: fake,
          rearmGap: Duration.zero,
        );
        final List<String> finals = <String>[];
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: finals.add,
          autoRestart: true,
        );

        fake.emitResult(fake.resultOf('halo', true));
        fake.emitStatus(SpeechToText.doneStatus);
        await _flushRears();

        // Re-armed in the SAME locale; the new session delivers finals.
        expect(fake.listenCalls, 2);
        expect(fake.listenLocaleIds, <String?>['en_US', 'en_US']);
        expect(service.isListening, isTrue);

        fake.emitResult(fake.resultOf('yang kedua', true));
        expect(finals, <String>['halo', 'yang kedua']);

        // The hang-up ends the line — and a LATE done from the killed
        // session never brings the mic back.
        await service.stop();
        expect(service.isListening, isFalse);
        fake.emitStatus(SpeechToText.doneStatus);
        await _flushRears();
        expect(fake.listenCalls, 2);
      },
    );

    test('an idle silence error (no_match) re-arms too', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
      );
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
        autoRestart: true,
      );

      fake.emitError(SpeechRecognitionError('error_no_match', true));
      await _flushRears();

      // Silence is an open line's heartbeat: the error surfaced AND the
      // mic came back.
      expect(errors, <String>['error_no_match']);
      expect(fake.listenCalls, 2);
      expect(service.isListening, isTrue);
    });

    test('five refused re-arms disarm the loop and say so once', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      fake.throwingListen = true;
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
      );
      final List<String> errors = <String>[];
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        onError: errors.add,
        autoRestart: true,
      );
      await _flushRears();

      // The initial refusal plus four retries, then the budget's
      // verdict — the ONLY error the loop ever reports for itself.
      expect(fake.listenCalls, 5);
      expect(errors, <String>['error_listening_failed']);
      expect(service.isListening, isFalse);

      // Disarmed: even a platform comeback goes unnoticed.
      fake.throwingListen = false;
      fake.emitStatus(SpeechToText.doneStatus);
      await _flushRears();
      expect(fake.listenCalls, 5);
    });

    test('a listening status observed after scheduling aborts the pending '
        're-arm (one mic, one session)', () async {
      final _FakeSpeechToText fake = _FakeSpeechToText();
      int clockMicros = 1000;
      final VoiceSttService service = VoiceSttService(
        engine: fake,
        rearmGap: Duration.zero,
        nowMicros: () => clockMicros,
      );
      await service.listen(
        localeCode: 'en',
        onPartial: (String text) {},
        onFinal: (String text) {},
        autoRestart: true,
      );

      fake.emitStatus(SpeechToText.listeningStatus); // session born
      clockMicros = 2000;
      fake.emitStatus(SpeechToText.doneStatus); // schedules at 2000
      clockMicros = 3000;
      fake.emitStatus(
        SpeechToText.listeningStatus,
      ); // a session came up at 3000
      await _flushRears();

      // The re-arm aborted: the mic was already alive again.
      expect(fake.listenCalls, 1);
    });

    test(
      'a language switch mid-call keeps the loop in the NEW locale',
      () async {
        final _FakeSpeechToText fake = _FakeSpeechToText();
        final VoiceSttService service = VoiceSttService(
          engine: fake,
          rearmGap: Duration.zero,
        );
        await service.listen(
          localeCode: 'en',
          onPartial: (String text) {},
          onFinal: (String text) {},
          autoRestart: true,
        );

        fake.emitStatus(SpeechToText.doneStatus); // mic down, re-arm pending
        await service.listen(
          localeCode: 'id',
          onPartial: (String text) {},
          onFinal: (String text) {},
          autoRestart: true,
        );
        await _flushRears();

        // The switch cancelled the pending re-arm and started the new
        // locale itself; the loop continues from THERE, in Indonesian.
        expect(fake.listenLocaleIds, <String?>['en_US', 'id_ID']);

        fake.emitStatus(SpeechToText.doneStatus);
        await _flushRears();

        expect(fake.listenLocaleIds, <String?>['en_US', 'id_ID', 'id_ID']);
        expect(service.isListening, isTrue);
      },
    );
  });
}

/// Real-time drain for the service's zero-gap re-arm timers: every
/// re-arm in a chain is due before this 20ms future resolves, so one
/// await flushes the whole chain deterministically.
Future<void> _flushRears() {
  return Future<void>.delayed(const Duration(milliseconds: 20));
}
