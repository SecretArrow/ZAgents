import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart' show FlutterTts;
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/models.dart' show AppSettings, LlmEngine;
import 'package:zagents/services/llm_client.dart'
    show AssistantTurn, LlmClient, LlmConfig, LlmException;
import 'package:zagents/services/voice_call_controller.dart';
import 'package:zagents/services/voice_stt_service.dart';
import 'package:zagents/services/voice_tts_service.dart';
import 'package:zagents/ui/screens/voice_call_screen.dart';
import 'package:zagents/ui/theme.dart' show buildDarkTheme;

import '../../test/support/test_doubles.dart'
    show ScriptedLlmClient, testOverrides;

/// v1.58.0 voice call screen — widget coverage of the S9 controller
/// against the REAL VoiceSttService/VoiceTtsService over constructor
/// injected fake plugin engines (the exact mechanics of the sibling
/// voice_stt_service_test.dart fake, plus a scripted FlutterTts engine):
///
///  * connecting gate → listening settle (mic starts in en_US);
///  * 'Please speak English.' pins the language, speaks the ack with
///    the TTS re-language, and never touches the LLM;
///  * an ordinary Indonesian turn → LLM turn built from the voice
///    prompt block → reply spoken in id-ID → listening again;
///  * a mid-call language change re-aims the mic (en_US) and speaks
///    the English reply;
///  * a TTS-unsupported language surfaces the hint, speaks nothing
///    and keeps listening;
///  * an LLM error surfaces the error line and keeps listening;
///  * the end button stops STT + TTS, marks the call ended and pops;
///  * a barge-in during speaking cuts TTS BEFORE the new turn.
///
/// Tests that need the call's inner state capture the ProviderContainer
/// through the host's Builder (the cron jobs harness pattern).
void main() {
  late Directory tempDir;
  late _FakeSpeechToText stt;
  late _FakeTtsEngine tts;
  late ProviderContainer captured;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('voice_call_test');
    stt = _FakeSpeechToText();
    tts = _FakeTtsEngine();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  AppSettings defaultSettings() => AppSettings(
    engine: LlmEngine.auto,
    providerName: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    apiKey: 'test-key',
    model: 'gpt-test',
    voiceAutoDetect: true,
    voiceResponseLanguage: 'auto',
    voiceSpeechRate: 0.5,
  );

  Widget host({LlmClient? llm, AppSettings? settings, Widget? home}) {
    return ProviderScope(
      overrides: <Override>[
        ...testOverrides(
          llm: llm,
          dir: tempDir,
          settings: settings ?? defaultSettings(),
          writeScreenshots: false,
        ),
        voiceSttServiceProvider.overrideWithValue(VoiceSttService(engine: stt)),
        voiceTtsServiceProvider.overrideWithValue(VoiceTtsService(engine: tts)),
      ],
      child: MaterialApp(
        theme: buildDarkTheme(),
        locale: const Locale('en'),
        supportedLocales: const <Locale>[Locale('en'), Locale('id')],
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
          zLocalizationsDelegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: home ?? const VoiceCallScreen(),
      ),
    );
  }

  /// Home variant that captures the container and opens the call via the
  /// screen's own entry point — proves the push/pop route flow.
  Widget openableHost(LlmClient llm) {
    return host(
      llm: llm,
      home: Builder(
        builder: (BuildContext context) {
          captured = ProviderScope.containerOf(context);
          return TextButton(
            key: const Key('open-call'),
            onPressed: () => VoiceCallScreen.open(context),
            child: const Text('open'),
          );
        },
      ),
    );
  }

  testWidgets('renders connecting, settles into listening', (
    WidgetTester tester,
  ) async {
    const AppStrings strings = AppStringsEn();
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'Baik, saya buatkan.'),
    ]);
    // Hold the mic probe so the connecting gate stays observable.
    stt.initGate = Completer<bool>();
    await tester.pumpWidget(host(llm: llm));

    expect(find.text(strings.voiceCallConnecting), findsOneWidget);

    stt.initGate!.complete(true);
    await tester.pumpAndSettle();
    expect(find.text(strings.voiceCallListening), findsOneWidget);
    expect(stt.listenCalls, 1);
    expect(stt.listenLocaleIds.single, 'en_US');
  });

  testWidgets("'Please speak English.' pins en, acks via TTS, no LLM call", (
    WidgetTester tester,
  ) async {
    const AppStrings strings = AppStringsEn();
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'ignored'),
    ]);
    await tester.pumpWidget(host(llm: llm));
    await tester.pumpAndSettle();
    expect(find.text(strings.voiceCallListening), findsOneWidget);

    stt.emitResult(stt.resultOf('Please speak English.', true));
    await tester.pumpAndSettle();

    expect(find.text('Speaking in English'), findsOneWidget);
    expect(tts.log, contains('setLanguage:en-US'));
    expect(tts.log, contains('speak:OK, speaking English'));
    expect(llm.calls, isEmpty);
    expect(find.text(strings.voiceCallListening), findsOneWidget);
  });

  testWidgets(
    'Indonesian turn: mic re-aimed to id_ID, LLM turn built, reply in id-ID',
    (WidgetTester tester) async {
      const AppStrings strings = AppStringsEn();
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'Baik, saya buatkan.'),
      ]);
      await tester.pumpWidget(host(llm: llm));
      await tester.pumpAndSettle();

      stt.emitResult(stt.resultOf('Tolong buatkan aplikasi dashboard', true));
      await tester.pumpAndSettle();

      // Mic steering: the first detection restarts STT in id_ID.
      expect(stt.listenLocaleIds, <String>['en_US', 'id_ID']);
      // The LLM turn: system prompt block + bare transcript.
      expect(llm.calls, hasLength(1));
      final Map<String, dynamic> system = llm.calls.single.first;
      final Map<String, dynamic> user = llm.calls.single.last;
      expect(system['role'], 'system');
      expect('${system['content']}', contains('VOICE LANGUAGE RULES'));
      expect(user['role'], 'user');
      expect(user['content'], 'Tolong buatkan aplikasi dashboard');
      // The reply is spoken in Indonesian, then the call listens again.
      expect(tts.log, contains('setLanguage:id-ID'));
      expect(tts.log, contains('speak:Baik, saya buatkan.'));
      expect(find.text(strings.voiceCallListening), findsOneWidget);
      expect(find.text('Detected language: Indonesian'), findsOneWidget);
      expect(find.text('Baik, saya buatkan.'), findsOneWidget);
    },
  );

  testWidgets(
    'language change mid-call: consensus flips, mic re-aimed to en_US, '
    'English reply spoken',
    (WidgetTester tester) async {
      const AppStrings strings = AppStringsEn();
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'Baik, saya buatkan.'),
        AssistantTurn(content: 'Sure, created.'),
        AssistantTurn(content: 'Done.'),
      ]);
      await tester.pumpWidget(host(llm: llm));
      await tester.pumpAndSettle();

      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await tester.pumpAndSettle();
      stt.emitResult(stt.resultOf('please create a folder', true));
      await tester.pumpAndSettle();
      stt.emitResult(stt.resultOf('please open the settings', true));
      await tester.pumpAndSettle();

      // Initial en_US, Indonesian steering, then the flip back to en_US.
      expect(stt.listenLocaleIds, <String>['en_US', 'id_ID', 'en_US']);
      expect(llm.calls, hasLength(3));
      // The English turn's system prompt carries the switch notice.
      final Map<String, dynamic> secondSystem = llm.calls[1].first;
      expect('${secondSystem['content']}', contains('Language switch'));
      expect(tts.log, contains('setLanguage:id-ID'));
      expect(tts.log, contains('setLanguage:en-US'));
      expect(tts.log, contains('speak:Sure, created.'));
      expect(find.text(strings.voiceCallListening), findsOneWidget);
      expect(find.text('Detected language: English'), findsOneWidget);
    },
  );

  testWidgets(
    'TTS-unsupported language: hint surfaced, nothing spoken, listening',
    (WidgetTester tester) async {
      const AppStrings strings = AppStringsEn();
      // Engine without a Swahili voice.
      tts = _FakeTtsEngine(languages: const <String>['en-US', 'id-ID']);
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'Sawa, nitakusaidia.'),
      ]);
      await tester.pumpWidget(host(llm: llm));
      await tester.pumpAndSettle();

      stt.emitResult(stt.resultOf('na hii sasa tafadhali', true));
      await tester.pumpAndSettle();

      expect(
        find.text(strings.voiceCallUnsupportedTts('Swahili')),
        findsOneWidget,
      );
      expect(tts.log.where((String e) => e.startsWith('speak:')), isEmpty);
      expect(find.text(strings.voiceCallListening), findsOneWidget);
      expect(find.text('Detected language: Swahili'), findsOneWidget);
    },
  );

  testWidgets('LLM error surfaces the error line and stays listening', (
    WidgetTester tester,
  ) async {
    const AppStrings strings = AppStringsEn();
    await tester.pumpWidget(host(llm: _ThrowingLlmClient()));
    await tester.pumpAndSettle();
    expect(find.text(strings.voiceCallListening), findsOneWidget);

    stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
    await tester.pumpAndSettle();

    expect(find.text('HTTP 500: exploded'), findsOneWidget);
    expect(find.text(strings.voiceCallListening), findsOneWidget);
    expect(stt.isListening, isTrue);
  });

  testWidgets('end button: STT and TTS stopped, phase ended, screen pops', (
    WidgetTester tester,
  ) async {
    const AppStrings strings = AppStringsEn();
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'Baik, saya buatkan.'),
    ]);
    await tester.pumpWidget(openableHost(llm));
    await tester.pump();
    await tester.tap(find.byKey(const Key('open-call')));
    await tester.pumpAndSettle();
    expect(find.text(strings.voiceCallListening), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-call-end')));
    await tester.pumpAndSettle();

    expect(stt.stopCalls, 1);
    expect(tts.log, contains('tts:stop'));
    expect(
      captured.read(voiceCallControllerProvider).phase,
      VoiceCallPhase.ended,
    );
    // Popped back to the entry host.
    expect(find.byKey(const Key('open-call')), findsOneWidget);
    expect(find.byKey(const Key('voice-phase-label')), findsNothing);
  });

  testWidgets(
    'barge-in: a final during speaking stops TTS before the new turn',
    (WidgetTester tester) async {
      const AppStrings strings = AppStringsEn();
      final List<String> trace = <String>[];
      tts.trace = trace;
      final _TracingScriptedLlm llm = _TracingScriptedLlm(<AssistantTurn>[
        AssistantTurn(content: 'Baik, saya buatkan.'),
        AssistantTurn(content: 'Sure, created.'),
      ], trace: trace);
      await tester.pumpWidget(host(llm: llm));
      await tester.pumpAndSettle();

      // First turn's utterance stays in flight until the barge-in stop.
      tts.hangNext = true;
      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      final Text phase = tester.widget<Text>(
        find.byKey(const Key('voice-phase-label')),
      );
      expect(phase.data, strings.voiceCallSpeaking);

      // The user talks over the reply.
      stt.emitResult(stt.resultOf('please create a folder', true));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      expect(trace.where((String e) => e == 'llm').length, 2);
      expect(
        trace.indexOf('tts:stop') < trace.lastIndexOf('llm'),
        isTrue,
        reason: 'TTS must be cut before the new turn runs',
      );
      expect(tts.log, contains('speak:Baik, saya buatkan.'));
      expect(tts.log, contains('speak:Sure, created.'));
      expect(find.text(strings.voiceCallListening), findsOneWidget);
    },
  );
}

/// Minimal fake implementing the public `SpeechToText` interface that
/// [VoiceSttService] uses — the exact mechanics of the sibling
/// voice_stt_service_test.dart fake (synchronous test driving, plugin
/// events replayed through the captured listeners), plus the optional
/// [initGate] that holds [initialize] open so the connecting gate of the
/// call can be observed deterministically.
class _FakeSpeechToText implements SpeechToText {
  /// Scripted engine locale ids returned by [locales].
  List<LocaleName> localesResult = const <LocaleName>[];

  /// When set, [initialize] resolves only after this completes.
  Completer<bool>? initGate;

  @override
  SpeechErrorListener? errorListener;
  @override
  SpeechStatusListener? statusListener;
  SpeechResultListener? resultListener;

  SpeechRecognitionError? lastEmittedError;
  String lastStatusValue = '';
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
  bool get isAvailable => true;

  @override
  bool get isListening => _listening;

  @override
  bool get isNotListening => !_listening;

  @override
  SpeechRecognitionError? get lastError => lastEmittedError;

  @override
  bool get hasError => lastEmittedError != null;

  @override
  Future<bool> get hasPermission async => true;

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
    final Completer<bool>? gate = initGate;
    if (gate != null) {
      await gate.future;
    }
    return true;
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
    resultListener = onResult;
    listenLocaleIds.add(listenOptions?.localeId ?? localeId);
    _listening = true;
  }

  @override
  void changePauseFor(Duration pauseFor) {}

  @override
  Future<List<LocaleName>> locales() async => localesResult;

  @override
  Future<LocaleName?> systemLocale() async => null;
}

/// Scripted flutter_tts engine: records every engine call into [log]
/// (and 'tts:stop' into [trace] when a shared one is attached), answers
/// getLanguages with [languages], and — while [hangNext] is armed —
/// keeps one speak() future open until stop() completes it, which is
/// how a barge-in releases the awaited utterance.
class _FakeTtsEngine extends FlutterTts {
  _FakeTtsEngine({this.languages = const <String>['en-US', 'id-ID']});

  /// Engine-reported language ids (getLanguages).
  final List<String> languages;

  /// Every engine call, 'method:detail' formatted.
  final List<String> log = <String>[];

  /// Optional shared event clock — 'tts:stop' lands here for ordering.
  List<String> trace = <String>[];

  /// Arm once: the NEXT speak() stays pending until stop().
  bool hangNext = false;

  int stopCalls = 0;
  Completer<void>? _pendingSpeak;

  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;

  @override
  Future<dynamic> get getLanguages async => languages;

  @override
  Future<dynamic> get getVoices async => const <dynamic>[];

  @override
  Future<dynamic> setLanguage(String language) async {
    log.add('setLanguage:$language');
    return 1;
  }

  @override
  Future<dynamic> setSpeechRate(double rate) async {
    log.add('setRate:$rate');
    return 1;
  }

  @override
  Future<dynamic> speak(String text, {bool focus = false}) async {
    log.add('speak:$text');
    if (hangNext) {
      hangNext = false;
      final Completer<void> pending = Completer<void>();
      _pendingSpeak = pending;
      return pending.future;
    }
    return 1;
  }

  @override
  Future<dynamic> stop() async {
    stopCalls++;
    log.add('tts:stop');
    trace.add('tts:stop');
    final Completer<void>? pending = _pendingSpeak;
    _pendingSpeak = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete();
    }
    return 1;
  }
}

/// LLM double that fails every completion — the LLM-error path.
class _ThrowingLlmClient implements LlmClient {
  @override
  Future<AssistantTurn> complete({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    Object? cancelKey,
  }) async {
    throw LlmException('HTTP 500: exploded');
  }
}

/// ScriptedLlmClient plus a shared event clock — every completion logs
/// 'llm' so barge-in ordering can be asserted against TTS stops.
class _TracingScriptedLlm extends ScriptedLlmClient {
  _TracingScriptedLlm(super.turns, {required this.trace});

  final List<String> trace;

  @override
  Future<AssistantTurn> complete({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    Object? cancelKey,
  }) async {
    trace.add('llm');
    return super.complete(
      config: config,
      messages: messages,
      tools: tools,
      onDelta: onDelta,
      shouldAbort: shouldAbort,
      cancelKey: cancelKey,
    );
  }
}
