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
  final bool initResult;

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
  });
}
