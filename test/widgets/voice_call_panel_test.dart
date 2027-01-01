import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart' show FlutterTts;
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:zagents/di.dart' show chatControllerProvider, chatStoreProvider;
import 'package:zagents/main.dart' show ZAgentsApp;
import 'package:zagents/models/models.dart' show AppSettings, ChatMessage, Role;
import 'package:zagents/services/llm_client.dart'
    show AssistantTurn, LlmClient, LlmConfig;
import 'package:zagents/services/voice_call_controller.dart';
import 'package:zagents/services/voice_stt_service.dart';
import 'package:zagents/services/voice_tts_service.dart';

import '../../test/support/test_doubles.dart'
    show InMemoryChatStore, ScriptedLlmClient, testOverrides;

/// v1.59.0 chat-anchored voice call — the panel lives INSIDE the open
/// chat page (never a pushed route), every utterance is written into the
/// open chat as a real user message, the chat's own reply is spoken
/// aloud, and the AI-assisted processing setting routes the raw
/// transcript through the AI provider first. All flows run against the
/// REAL chat pipeline (ZAgentsApp + home shell) with constructor
/// injected fake STT/TTS plugin engines.
///
///  * the entry toggle starts the call inline — the composer (the chat
///    page itself) never leaves the screen, no route is pushed;
///  * an ordinary Indonesian turn: user message + reply land in the
///    open chat, the reply is spoken, the system prompt carries the
///    voice reply directive, and the mic re-aims to id_ID;
///  * v1.60.0 continuous-call flow: the platform ends the recognizer
///    session after every utterance (Android dictation) — the call
///    re-arms its own mic, DROPS the echo of its own spoken reply
///    (never answers itself), and a second turn runs over the same
///    open line until the hang-up button;
///  * v1.62.0 PROMPT-QUEUE multitasking: utterances settled while the
///    agent works ALL queue as their own chat prompts and run strictly
///    in speaking order (nothing spoken is overwritten or dropped), a
///    cumulative final re-delivery collapses into one prompt, a
///    barge-in cuts a HANGING utterance and the next turn still runs,
///    and the composer dictation mic is refused while the call owns
///    the recognizer;
///  * AI processing (default ON): the raw transcript is refined by the
///    provider first (call 1), the cleaned text is what lands in the
///    chat (call 2);
///  * a language command never touches the chat pipeline;
///  * a busy chat (typed run in flight) is WAITED FOR, then the spoken
///    turn lands after it;
///  * the end button stops STT + TTS and hides the panel;
///  * a dead mic leaves the permission note on screen until dismissed;
///  * the first mic locale follows the app language (id → id_ID).
void main() {
  late Directory tempDir;
  late _FakeSpeechToText stt;
  late _FakeTtsEngine tts;
  late ProviderContainer captured;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('voice_panel_test');
    stt = _FakeSpeechToText();
    tts = _FakeTtsEngine();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  AppSettings defaultSettings() => AppSettings(
    apiKey: 'test-key',
    model: 'gpt-test',
    // The auto-title extra would add an LLM call after the first chat
    // turn; off keeps the call-count assertions exact.
    autoTitle: false,
    voiceAiProcessing: false,
  );

  Widget wrap({LlmClient? llm, AppSettings? settings}) {
    return ProviderScope(
      overrides: <Override>[
        ...testOverrides(
          llm: llm,
          dir: tempDir,
          settings: settings ?? defaultSettings(),
          writeScreenshots: false,
        ),
        // The real ChatStore's disk IO parks the whole chat pipeline
        // chain (adoption reads, final persists) on the REAL event
        // loop, which a fake-async widget test never drains
        // deterministically — the in-memory double (built for exactly
        // this) makes every send/adopt/persist resolve in microtasks.
        chatStoreProvider.overrideWithValue(InMemoryChatStore()),
        // The 50ms re-arm gap lets the continuous-call flow drive the
        // mic's self-re-arm deterministically inside pump slices.
        voiceSttServiceProvider.overrideWithValue(
          VoiceSttService(
            engine: stt,
            rearmGap: const Duration(milliseconds: 50),
            // The watchdog is production hardening; a fake-async test
            // ending mid-call would fail on its armed timer.
            enableSilenceWatchdog: false,
          ),
        ),
        voiceTtsServiceProvider.overrideWithValue(VoiceTtsService(engine: tts)),
      ],
      child: const ZAgentsApp(),
    );
  }

  /// Grabs the container from the running app so the chat transcript
  /// itself can be asserted (the messages ARE the deliverable).
  Future<void> captureContainer(WidgetTester tester) async {
    captured = ProviderScope.containerOf(
      tester.element(find.byType(Navigator).first),
    );
  }

  Future<void> startCall(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('voice-call-entry')));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
  }

  /// Bounded real-time flush: the voice turn's post-send outcome (the
  /// chat run's completion rides real persistence IO) completes on the
  /// REAL event loop — each pump gives it real time. Pump in slices
  /// until the first speak lands, then settle whatever frames remain.
  Future<void> flushSpeak(WidgetTester tester) async {
    for (int i = 0; i < 30 && tts.log.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 30),
    );
  }

  /// Same flush for the SECOND spoken reply of a call (waits for the
  /// second speak entry, not the first).
  Future<void> flushSecondSpeak(WidgetTester tester) async {
    for (int i = 0; i < 30 && tts.speakCount < 2; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 30),
    );
  }

  /// v1.62.0 — generic real-time flush: pumps until [condition] holds
  /// (bounded), then settles whatever frames remain. Used for the
  /// prompt-queue flows whose several sequential turns each ride real
  /// persistence IO on the event loop.
  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxSlices = 150,
  }) async {
    for (int i = 0; i < maxSlices && !condition(); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 30),
    );
  }

  testWidgets(
    'entry toggle starts the call inline — the chat page stays on screen',
    (WidgetTester tester) async {
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'unused'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);

      // No call yet: the panel is not mounted at all.
      expect(find.byKey(const Key('voice-call-panel')), findsNothing);

      await startCall(tester);

      // The call panel is on the SAME page: the composer (the chat page
      // itself) never left the screen, and no route was pushed.
      expect(find.byKey(const Key('composer-field')), findsOneWidget);
      expect(find.byKey(const Key('voice-call-panel')), findsOneWidget);
      expect(find.text('Listening…'), findsOneWidget);
      expect(stt.listenLocaleIds, <String>['en_US']);
      expect(llm.calls, isEmpty);
    },
  );

  testWidgets(
    'an utterance lands in the open chat, the reply is spoken, mic re-aims',
    (WidgetTester tester) async {
      const String utterance = 'Tolong buatkan aplikasi dashboard';
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'Baik, saya buatkan.'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      stt.emitResult(stt.resultOf(utterance, true));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 30),
      );
      // The post-send tail (reply extraction → TTS speak) parks on the
      // chat run's real persistence IO — flush it with real time.
      await flushSpeak(tester);

      // THE point of v1.59.0: the utterance became a real chat message
      // in the OPEN chat, and the chat's own reply is on screen too.
      final List<ChatMessage> messages = captured
          .read(chatControllerProvider)
          .messages;
      expect(messages, hasLength(2));
      expect(messages.first.role, Role.user);
      expect(messages.first.content, utterance);
      expect(messages.last.role, Role.assistant);
      expect(messages.last.content, 'Baik, saya buatkan.');
      expect(find.text('Baik, saya buatkan.'), findsOneWidget);

      // The reply was spoken aloud.
      expect(tts.log, contains('speak:Baik, saya buatkan.'));

      // The chat run carried the voice reply directive on its system
      // prompt (reply language + the first-detection switch notice).
      expect(llm.calls, hasLength(1));
      final Map<String, dynamic> system = llm.calls.single.first;
      final Map<String, dynamic> user = llm.calls.single.last;
      expect(system['role'], 'system');
      expect('${system['content']}', contains('VOICE CALL REPLY RULES'));
      expect('${system['content']}', contains('Language switch'));
      expect(user['role'], 'user');
      expect('${user['content']}', utterance);

      // Auto-detection steered the mic into Indonesian.
      expect(stt.listenLocaleIds, <String>['en_US', 'id_ID']);
      expect(find.text('Listening…'), findsOneWidget);
    },
  );

  // v1.71.0 — the live-call panel shows a duration timer and the hang-up
  // button carries the CALL-END icon (it was a mic icon before).
  testWidgets('a live call shows the duration timer and call-end icon', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(wrap());
    await tester.pump();
    await startCall(tester);

    expect(find.byKey(const Key('voice-call-duration')), findsOneWidget);
    // The HANG-UP button now carries the call-end icon (the phase
    // indicator on the left stays a mic while listening; the app-bar
    // entry toggle shows one too — scope to the panel).
    expect(
      find.descendant(
        of: find.byKey(const Key('voice-call-panel')),
        matching: find.byIcon(Icons.call_end_rounded),
      ),
      findsOneWidget,
    );

    await flushSpeak(tester);
    final bool ended = await tester.binding.handlePopRoute();
    expect(ended, isTrue);
  });

  testWidgets('a continuous call: the mic re-arms after every utterance, never '
      'hears itself, and a second turn runs — only hang-up stops it', (
    WidgetTester tester,
  ) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'Baik, saya buatkan.'),
      AssistantTurn(content: 'Sama-sama.'),
    ]);
    await tester.pumpWidget(wrap(llm: llm));
    await tester.pump();
    await captureContainer(tester);
    await startCall(tester);

    // Turn 1: utterance → written into the open chat → reply spoken.
    stt.emitResult(stt.resultOf('Tolong buatkan aplikasi', true));
    await flushSpeak(tester);
    expect(tts.speakCount, 1);
    expect(captured.read(chatControllerProvider).messages, hasLength(2));

    // Android ends the recognizer session after EVERY settled
    // utterance — a continuous call must re-arm its own mic. 3
    // listens: the initial en_US, the detection steer to id_ID, and
    // the self-re-arm that keeps the line open.
    stt.emitStatus(SpeechToText.doneStatus);
    await tester.pump(const Duration(milliseconds: 200));
    expect(stt.listenCalls, 3);
    expect(stt.listenLocaleIds.last, 'id_ID');

    // The mic hears the reply still hanging in the air — the call
    // does NOT start a turn over its own speaker and answer itself.
    stt.emitResult(stt.resultOf('Baik, saya buatkan.', true));
    await tester.pump(const Duration(milliseconds: 200));
    expect(llm.calls, hasLength(1));
    expect(captured.read(chatControllerProvider).messages, hasLength(2));

    // The user speaks again — a real second turn over the same
    // open line, written into the same chat, spoken back.
    stt.emitResult(stt.resultOf('Terima kasih', true));
    await flushSecondSpeak(tester);

    final List<ChatMessage> messages = captured
        .read(chatControllerProvider)
        .messages;
    expect(messages.map((ChatMessage m) => m.content), <String>[
      'Tolong buatkan aplikasi',
      'Baik, saya buatkan.',
      'Terima kasih',
      'Sama-sama.',
    ]);
    expect(tts.speakCount, 2);
    expect(tts.log, contains('speak:Sama-sama.'));

    // Nothing ended the call — the line is still open.
    expect(
      captured.read(voiceCallControllerProvider).phase,
      VoiceCallPhase.listening,
    );
    expect(find.byKey(const Key('voice-call-panel')), findsOneWidget);
  });

  testWidgets('AI processing (default ON) refines the raw transcript first', (
    WidgetTester tester,
  ) async {
    const String raw = 'tolong buatkan aplikasi dashboard uh';
    const String refined = 'Tolong buatkan aplikasi dashboard.';
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: refined),
      AssistantTurn(content: 'Baik, sudah dibuat.'),
    ]);
    await tester.pumpWidget(
      wrap(
        llm: llm,
        settings: AppSettings(
          apiKey: 'test-key',
          model: 'gpt-test',
          autoTitle: false,
        ),
      ),
    );
    await tester.pump();
    await captureContainer(tester);
    await startCall(tester);

    stt.emitResult(stt.resultOf(raw, true));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 30),
    );
    // Same real-time flush as the plain turn before asserting the speak.
    await flushSpeak(tester);

    // Call 1 = the refinement: the post-processor prompt and the RAW
    // transcript; call 2 = the chat turn with the REFINED text.
    expect(llm.calls, hasLength(2));
    final Map<String, dynamic> refineSystem = llm.calls.first.first;
    final Map<String, dynamic> refineUser = llm.calls.first.last;
    expect('${refineSystem['content']}', contains('speech post-processor'));
    expect('${refineUser['content']}', raw);
    final Map<String, dynamic> chatSystem = llm.calls.last.first;
    final Map<String, dynamic> chatUser = llm.calls.last.last;
    expect('${chatSystem['content']}', contains('VOICE CALL REPLY RULES'));
    expect('${chatUser['content']}', refined);

    // The REFINED text is what was written into the open chat, and
    // the chat's reply was spoken.
    final List<ChatMessage> messages = captured
        .read(chatControllerProvider)
        .messages;
    expect(messages.first.content, refined);
    expect(messages.last.content, 'Baik, sudah dibuat.');
    expect(tts.log, contains('speak:Baik, sudah dibuat.'));
  });

  testWidgets('a language command never touches the chat pipeline', (
    WidgetTester tester,
  ) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'ignored'),
    ]);
    await tester.pumpWidget(wrap(llm: llm));
    await tester.pump();
    await captureContainer(tester);
    await startCall(tester);

    stt.emitResult(stt.resultOf('Please speak English.', true));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 30),
    );

    expect(tts.log, contains('speak:OK, speaking English'));
    expect(llm.calls, isEmpty);
    expect(captured.read(chatControllerProvider).messages, isEmpty);
    expect(find.byKey(const Key('voice-language-chip')), findsOneWidget);
  });

  testWidgets(
    'a busy chat is waited for — the spoken turn lands after the typed one',
    (WidgetTester tester) async {
      final _GatedTurnLlm llm = _GatedTurnLlm(<AssistantTurn>[
        AssistantTurn(content: 'Jawaban pertama.'),
        AssistantTurn(content: 'Jawaban kedua.'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      // The user types a message while the call is live… the typed run
      // HOLDS on the gate, so the chat is provably busy when the voice
      // turn starts.
      await tester.enterText(
        find.byKey(const Key('composer-field')),
        'Hai agent',
      );
      await tester.tap(find.byKey(const Key('send-button')));
      await tester.pump(); // the typed run claims the chat (call in flight)
      // …and speaks right over it.
      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await tester.pump(const Duration(milliseconds: 50));
      // The voice turn is now parked in the busy-wait listener.
      expect(llm.calls, hasLength(1));

      // Release the typed run; the busy-wait listener sees the chat
      // free up the moment the run finishes, then the spoken turn lands
      // after it — flushed with real time for the runs' persistence.
      llm.releaseFirst();
      await flushSpeak(tester);

      // Diagnostic first: WHERE the voice turn sits (parked in the
      // busy wait? mid-run? errored?) before the transcript assertions.
      final VoiceCallState callNow = captured.read(voiceCallControllerProvider);
      expect(
        llm.calls,
        hasLength(2),
        reason:
            'voice phase=${callNow.phase} error=${callNow.error} '
            'transcript=${callNow.lastTranscript} tts=${tts.log}',
      );

      // Both turns ran, in order: the typed one first, the spoken one
      // after it — and both exchanges are written in the open chat.
      final List<ChatMessage> messages = captured
          .read(chatControllerProvider)
          .messages;
      expect(messages.map((ChatMessage m) => m.content), <String>[
        'Hai agent',
        'Jawaban pertama.',
        'tolong buatkan aplikasi',
        'Jawaban kedua.',
      ]);

      // Only the VOICE turn's reply is spoken — the typed exchange
      // stays text-only exactly like before the call existed.
      expect(tts.log, isNot(contains('speak:Jawaban pertama.')));
      expect(tts.log, contains('speak:Jawaban kedua.'));
    },
  );

  // v1.62.0 — the PROMPT QUEUE: every settled utterance is one queued
  // prompt exactly like a typed message, worked in speaking order;
  // nothing spoken while the agent works is ever overwritten or
  // dropped, and a barge-in over a hung engine unwedges the loop.
  testWidgets(
    'multitasking: utterances spoken while the agent works ALL become chat '
    'prompts in order',
    (WidgetTester tester) async {
      final _GatedTurnLlm llm = _GatedTurnLlm(<AssistantTurn>[
        AssistantTurn(content: 'Jawaban pertama.'),
        AssistantTurn(content: 'Jawaban kedua.'),
        AssistantTurn(content: 'Jawaban ketiga.'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      // Turn 1 runs and holds on the gate — the agent is provably
      // busy while the user keeps talking.
      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await tester.pump(const Duration(milliseconds: 100));
      expect(llm.calls, hasLength(1));

      // The user keeps speaking while the agent works: BOTH further
      // utterances must queue as their own prompts (the old newest-
      // wins slot discarded the first of them).
      stt.emitResult(stt.resultOf('tolong buatkan laporan', true));
      stt.emitResult(stt.resultOf('tolong buatkan ringkasan', true));
      await tester.pump(const Duration(milliseconds: 100));

      // Release the agent's run: turn 1 lands and speaks, then the
      // queued turns run strictly in speaking order.
      llm.releaseFirst();
      await pumpUntil(tester, () => tts.speakCount >= 3);

      final List<ChatMessage> messages = captured
          .read(chatControllerProvider)
          .messages;
      expect(messages.map((ChatMessage m) => m.content), <String>[
        'tolong buatkan aplikasi',
        'Jawaban pertama.',
        'tolong buatkan laporan',
        'Jawaban kedua.',
        'tolong buatkan ringkasan',
        'Jawaban ketiga.',
      ]);
      expect(llm.calls, hasLength(3));
      expect(tts.log, contains('speak:Jawaban ketiga.'));
      expect(
        captured.read(voiceCallControllerProvider).phase,
        VoiceCallPhase.listening,
      );
    },
  );

  testWidgets(
    'a cumulative final re-delivery (a, a b) collapses into ONE queued '
    'prompt while the earlier final is still queued',
    (WidgetTester tester) async {
      final _GatedTurnLlm llm = _GatedTurnLlm(<AssistantTurn>[
        AssistantTurn(content: 'Jawaban pertama.'),
        AssistantTurn(content: 'Jawaban kedua.'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      // Turn 1 holds the agent busy.
      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await tester.pump(const Duration(milliseconds: 100));
      // A second utterance is queued, then the platform RE-DELIVERS it
      // cumulatively (iOS-style: the same utterance, more of it).
      stt.emitResult(stt.resultOf('tolong buatkan laporan', true));
      stt.emitResult(stt.resultOf('tolong buatkan laporan keuangan', true));
      await tester.pump(const Duration(milliseconds: 100));

      llm.releaseFirst();
      await pumpUntil(tester, () => tts.speakCount >= 2);

      // ONE queued prompt, not two near-duplicates: the cumulative
      // re-delivery REPLACED the queued tail.
      final List<ChatMessage> messages = captured
          .read(chatControllerProvider)
          .messages;
      expect(messages.map((ChatMessage m) => m.content), <String>[
        'tolong buatkan aplikasi',
        'Jawaban pertama.',
        'tolong buatkan laporan keuangan',
        'Jawaban kedua.',
      ]);
      expect(llm.calls, hasLength(2));
    },
  );

  testWidgets(
    'a barge-in cuts a HANGING utterance and the next turn still runs '
    '(the cut completer unwedges the loop)',
    (WidgetTester tester) async {
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'Jawaban pertama.'),
        AssistantTurn(content: 'Jawaban kedua.'),
      ]);
      // The FIRST speak never settles — an engine whose speak()
      // future hangs after its stop (a real flutter_tts behavior on
      // some platforms). Only the barge-in's cut completer may
      // release the turn.
      tts.hangSpeaksBefore = 1;
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      stt.emitResult(stt.resultOf('tolong buatkan aplikasi', true));
      await pumpUntil(
        tester,
        () =>
            captured.read(voiceCallControllerProvider).phase ==
            VoiceCallPhase.speaking,
      );
      expect(tts.log, contains('speak:Jawaban pertama.'));

      // The user barge-ins over the hung utterance: the cut releases
      // the turn NOW and the new prompt must still be processed.
      stt.emitResult(stt.resultOf('tolong buatkan juga laporan', true));
      await pumpUntil(tester, () => tts.speakCount >= 2);

      final List<ChatMessage> messages = captured
          .read(chatControllerProvider)
          .messages;
      expect(messages.map((ChatMessage m) => m.content), <String>[
        'tolong buatkan aplikasi',
        'Jawaban pertama.',
        'tolong buatkan juga laporan',
        'Jawaban kedua.',
      ]);
      expect(tts.log, contains('speak:Jawaban kedua.'));
      expect(tts.log, contains('tts:stop'));
      expect(
        captured.read(voiceCallControllerProvider).phase,
        VoiceCallPhase.listening,
      );
    },
  );

  testWidgets('the composer dictation mic is refused while a call is live (one '
      'recognizer, one owner)', (WidgetTester tester) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'unused'),
    ]);
    await tester.pumpWidget(wrap(llm: llm));
    await tester.pump();
    await captureContainer(tester);
    await startCall(tester);
    final int callListens = stt.listenCalls;
    expect(callListens, 1);

    await tester.tap(find.byKey(const Key('mic-button')));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    // Refused with the hint; the call's recognizer never touched.
    expect(
      find.text('The voice call is using the microphone — hang up first'),
      findsOneWidget,
    );
    expect(stt.listenCalls, callListens);
    expect(
      captured.read(voiceCallControllerProvider).phase,
      VoiceCallPhase.listening,
    );
  });

  testWidgets('the end button stops mic and speaker and hides the panel', (
    WidgetTester tester,
  ) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'unused'),
    ]);
    await tester.pumpWidget(wrap(llm: llm));
    await tester.pump();
    await captureContainer(tester);
    await startCall(tester);
    expect(find.byKey(const Key('voice-call-panel')), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-call-end')));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    expect(stt.stopCalls, 1);
    expect(tts.log, contains('tts:stop'));
    expect(
      captured.read(voiceCallControllerProvider).phase,
      VoiceCallPhase.ended,
    );
    expect(find.byKey(const Key('voice-call-panel')), findsNothing);
    // The chat page itself is untouched by the call having existed.
    expect(find.byKey(const Key('composer-field')), findsOneWidget);
  });

  testWidgets(
    'a dead mic leaves the permission note on screen until dismissed',
    (WidgetTester tester) async {
      stt.initResult = false;
      final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
        AssistantTurn(content: 'unused'),
      ]);
      await tester.pumpWidget(wrap(llm: llm));
      await tester.pump();
      await captureContainer(tester);
      await startCall(tester);

      // The call died, but the WHY stays readable on the chat page.
      expect(find.text('Microphone permission denied'), findsOneWidget);
      expect(find.text('Call ended'), findsOneWidget);
      expect(find.byKey(const Key('voice-call-panel')), findsOneWidget);

      // Dismissing clears the note and the panel.
      await tester.tap(find.byKey(const Key('voice-call-end')));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('voice-call-panel')), findsNothing);
      expect(captured.read(voiceCallControllerProvider).error, isNull);
    },
  );

  testWidgets('the first mic locale follows the app language', (
    WidgetTester tester,
  ) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'unused'),
    ]);
    await tester.pumpWidget(
      wrap(
        llm: llm,
        settings: AppSettings(
          apiKey: 'test-key',
          model: 'gpt-test',
          languageCode: 'id',
          voiceAiProcessing: false,
        ),
      ),
    );
    await tester.pump();
    await startCall(tester);

    expect(stt.listenLocaleIds, <String>['id_ID']);
  });

  testWidgets('every listen session rides the configured silence threshold '
      '(v1.66.0)', (WidgetTester tester) async {
    final ScriptedLlmClient llm = ScriptedLlmClient(<AssistantTurn>[
      AssistantTurn(content: 'unused'),
    ]);
    await tester.pumpWidget(
      wrap(
        llm: llm,
        settings: AppSettings(
          apiKey: 'test-key',
          model: 'gpt-test',
          voiceAiProcessing: false,
          // A non-default break: the call must pass EXACTLY what the
          // user set, not its own default.
          voiceSilenceSeconds: 3.5,
        ),
      ),
    );
    await tester.pump();
    await startCall(tester);

    expect(stt.listenPauseFors, <Duration?>[
      const Duration(milliseconds: 3500),
    ]);
  });
}

/// Minimal fake implementing the public `SpeechToText` interface that
/// [VoiceSttService] uses — the exact mechanics of the sibling
/// voice_stt_service_test.dart fake (synchronous test driving, plugin
/// events replayed through the captured listeners).
class _FakeSpeechToText implements SpeechToText {
  /// What [initialize] answers — false simulates a dead mic.
  bool initResult = true;

  @override
  SpeechErrorListener? errorListener;
  @override
  SpeechStatusListener? statusListener;
  SpeechResultListener? resultListener;

  int listenCalls = 0;
  int stopCalls = 0;
  final List<String?> listenLocaleIds = <String?>[];

  /// v1.66.0 — the pauseFor each listen session received: the silence
  /// threshold the call passes from its settings.
  final List<Duration?> listenPauseFors = <Duration?>[];
  bool _listening = false;

  /// Test drivers that replay plugin events onto captured listeners.
  void emitResult(SpeechRecognitionResult result) =>
      resultListener?.call(result);

  /// Replays a platform status event (listening / notListening /
  /// done) onto the captured status listener — what the continuous
  /// call flow uses to simulate Android's per-utterance session ends.
  void emitStatus(String status) {
    if (status == SpeechToText.listeningStatus) {
      _listening = true;
    } else if (status == SpeechToText.notListeningStatus ||
        status == SpeechToText.doneStatus) {
      _listening = false;
    }
    statusListener?.call(status);
  }

  SpeechRecognitionResult resultOf(String words, bool finalResult) =>
      SpeechRecognitionResult(<SpeechRecognitionWords>[
        SpeechRecognitionWords(words, null, -1),
      ], finalResult ? ResultType.finalResult.value : ResultType.partial.value);

  // ---- SpeechToText interface ---------------------------------------

  @override
  SpeechPhraseAggregator? unexpectedPhraseAggregator;

  @override
  bool get hasRecognized => false;

  @override
  String get lastRecognizedWords => '';

  @override
  String get lastStatus => '';

  @override
  double get lastSoundLevel => 0;

  @override
  bool get isAvailable => true;

  @override
  bool get isListening => _listening;

  @override
  bool get isNotListening => !_listening;

  @override
  SpeechRecognitionError? get lastError => null;

  @override
  bool get hasError => false;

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
    errorListener = onError;
    statusListener = onStatus;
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
    resultListener = onResult;
    listenLocaleIds.add(listenOptions?.localeId ?? localeId);
    listenPauseFors.add(listenOptions?.pauseFor);
    _listening = true;
  }

  @override
  void changePauseFor(Duration pauseFor) {}

  @override
  Future<List<LocaleName>> locales() async => const <LocaleName>[];

  @override
  Future<LocaleName?> systemLocale() async => null;
}

/// Scripted flutter_tts engine: records every engine call into [log],
/// answers getLanguages with a usable set (en-US + id-ID).
class _FakeTtsEngine extends FlutterTts {
  _FakeTtsEngine();

  final List<String> log = <String>[];

  /// v1.62.0 — when non-null, the first [hangSpeaksBefore] speak()
  /// calls return a future that NEVER settles (an engine whose
  /// speak() promise hangs after its stop) — the cut-completer
  /// regression harness.
  int? hangSpeaksBefore;
  int _speakIndex = 0;

  /// How many utterances were spoken so far.
  int get speakCount =>
      log.where((String entry) => entry.startsWith('speak:')).length;

  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;

  @override
  Future<dynamic> get getLanguages async => const <String>['en-US', 'id-ID'];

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
    _speakIndex++;
    if (hangSpeaksBefore != null && _speakIndex <= hangSpeaksBefore!) {
      return Completer<dynamic>().future; // deliberately never settles
    }
    return 1;
  }

  @override
  Future<dynamic> stop() async {
    log.add('tts:stop');
    return 1;
  }
}

/// Scripted client whose FIRST completion parks on a gate until the
/// test releases it — how a widget test keeps a typed chat run provably
/// in flight while the voice turn's busy-wait poll has to wait it out.
class _GatedTurnLlm implements LlmClient {
  _GatedTurnLlm(this.turns);

  final List<AssistantTurn> turns;

  /// Every wire captured, in call order.
  final List<List<Map<String, dynamic>>> calls = <List<Map<String, dynamic>>>[];

  final Completer<void> _first = Completer<void>();
  bool _released = false;

  /// Unblocks the held first turn (idempotent).
  void releaseFirst() {
    if (_released) return;
    _released = true;
    if (!_first.isCompleted) _first.complete();
  }

  @override
  Future<AssistantTurn> complete({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    Object? cancelKey,
  }) async {
    calls.add(messages);
    if (calls.length == 1 && !_released) {
      await _first.future;
    }
    final AssistantTurn turn = calls.length <= turns.length
        ? turns[calls.length - 1]
        : turns.last;
    if (turn.content.isNotEmpty && onDelta != null) {
      onDelta(turn.content);
    }
    return turn;
  }
}
