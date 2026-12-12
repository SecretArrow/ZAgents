import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_languages.dart';
import 'package:zagents/services/voice_tts_service.dart';

/// Method-channel tests for the multilingual TTS service: the 'flutter_tts'
/// plugin is mocked with TestDefaultBinaryMessengerBinding, scripting the
/// answers the service's contract promises to tolerate — including the
/// dead engine that answers nothing at all.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel channel = MethodChannel('flutter_tts');

  /// Every call the service made into the engine, in order.
  final List<MethodCall> calls = <MethodCall>[];
  late VoiceTtsService service;

  setUp(() {
    calls.clear();
    service = VoiceTtsService();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  /// Installs the scripted engine: [languages]/[voices] override the
  /// canned answers; [dead] makes every call answer null — what a missing
  /// plugin looks like from Dart.
  void installEngine({
    List<String>? languages,
    List<Map<String, String>>? voices,
    bool dead = false,
  }) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
          calls.add(call);
          if (dead) return null;
          switch (call.method) {
            case 'getLanguages':
              return languages ?? const <String>['en-US', 'id-ID', 'ja-JP'];
            case 'getVoices':
              return voices ??
                  const <Map<String, String>>[
                    <String, String>{'name': 'v1', 'locale': 'id-ID'},
                    <String, String>{'name': 'v2', 'locale': 'en-US'},
                  ];
          }
          // awaitSpeakCompletion / setLanguage / setVoice / setSpeechRate /
          // speak / stop all acknowledge with 1.
          return 1;
        });
  }

  List<String> methodNames() => <String>[
    for (final MethodCall c in calls) c.method,
  ];

  group('isReady', () {
    test('probes awaitSpeakCompletion(true) and answers true', () async {
      installEngine();

      expect(await service.isReady(), isTrue);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'awaitSpeakCompletion');
      expect(calls.single.arguments, isTrue);
    });
  });

  group('availableLanguages', () {
    test(
      'intersects engine ids with the registry, in registry order',
      () async {
        installEngine();

        final List<VoiceLanguage> langs = await service.availableLanguages();

        expect(langs.map((VoiceLanguage l) => l.code).toList(), <String>[
          'id',
          'en',
          'ja',
        ]);
        expect(langs.first.nativeName, 'Bahasa Indonesia');
      },
    );

    test('ignores engine ids without a registry row', () async {
      installEngine(languages: <String>['en-US', 'xx-XX', 'en-GB']);

      final List<VoiceLanguage> langs = await service.availableLanguages();

      expect(langs.map((VoiceLanguage l) => l.code).toList(), <String>['en']);
    });
  });

  group('supportsLanguage', () {
    test('is true for reported rows, probed once and then cached', () async {
      installEngine();

      expect(await service.supportsLanguage('id'), isTrue);
      expect(await service.supportsLanguage('en'), isTrue);
      expect(await service.supportsLanguage('ja'), isTrue);
      expect(
        calls.where((MethodCall c) => c.method == 'getLanguages'),
        hasLength(1),
      );
    });

    test('is false for unreported or unknown codes', () async {
      installEngine();

      expect(await service.supportsLanguage('ko'), isFalse);
      expect(await service.supportsLanguage('xx'), isFalse);
      expect(await service.supportsLanguage(''), isFalse);
    });
  });

  group('bestVoiceFor', () {
    test(
      'returns the engine voice whose locale matches the language',
      () async {
        installEngine();

        expect(await service.bestVoiceFor('id'), 'v1');
        expect(await service.bestVoiceFor('en'), 'v2');
      },
    );

    test('prefers a matching preferredVoice, else the first', () async {
      installEngine();

      expect(await service.bestVoiceFor('en', preferredVoice: 'v2'), 'v2');
      // A preferred name that matches no candidate falls back.
      expect(await service.bestVoiceFor('id', preferredVoice: 'v2'), 'v1');
    });

    test('is null without a registry row or a matching voice', () async {
      installEngine();

      expect(await service.bestVoiceFor('xx'), isNull);
      expect(await service.bestVoiceFor('ko'), isNull);
    });

    test(
      'Mandarin prefers zh-CN over zh-TW over zh-HK; pt prefers pt-BR',
      () async {
        installEngine(
          voices: <Map<String, String>>[
            <String, String>{'name': 'hk', 'locale': 'zh-HK'},
            <String, String>{'name': 'tw', 'locale': 'zh_TW'},
            <String, String>{'name': 'cn', 'locale': 'zh-CN'},
          ],
        );
        expect(await service.bestVoiceFor('zh'), 'cn');

        installEngine(
          voices: <Map<String, String>>[
            <String, String>{'name': 'hk', 'locale': 'zh-HK'},
            <String, String>{'name': 'tw', 'locale': 'zh_TW'},
          ],
        );
        expect(await service.bestVoiceFor('zh'), 'tw');

        installEngine(
          voices: <Map<String, String>>[
            <String, String>{'name': 'hk', 'locale': 'zh-HK'},
          ],
        );
        expect(await service.bestVoiceFor('zh'), 'hk');

        installEngine(
          voices: <Map<String, String>>[
            <String, String>{'name': 'lisboa', 'locale': 'pt-PT'},
            <String, String>{'name': 'paulo', 'locale': 'pt-BR'},
          ],
        );
        expect(await service.bestVoiceFor('pt'), 'paulo');
      },
    );
  });

  group('speak', () {
    test('drives setLanguage, setVoice, setSpeechRate, speak', () async {
      installEngine();

      await service.speak('Halo dunia', baseCode: 'id');

      expect(methodNames(), <String>[
        'awaitSpeakCompletion',
        'getVoices',
        'setLanguage',
        'setVoice',
        'setSpeechRate',
        'speak',
      ]);
      expect(calls[0].arguments, isTrue); // completion armed
      expect(calls[2].arguments, 'id-ID'); // registry row ttsLocale
      final Map<dynamic, dynamic> voiceArgs =
          calls[3].arguments as Map<dynamic, dynamic>;
      expect(voiceArgs['name'], 'v1');
      expect(voiceArgs['locale'], 'id-ID');
      expect(calls[4].arguments, 0.5); // default rate
      expect(calls[5].arguments, 'Halo dunia');
    });

    test('honors an explicit voice and a custom rate', () async {
      installEngine();

      await service.speak('Hello', baseCode: 'en', voiceName: 'v2', rate: 1.25);

      expect(calls[2].arguments, 'en-US');
      final Map<dynamic, dynamic> voiceArgs =
          calls[3].arguments as Map<dynamic, dynamic>;
      expect(voiceArgs['name'], 'v2');
      expect(voiceArgs['locale'], 'en-US');
      expect(calls[4].arguments, 1.25);
      expect(calls[5].arguments, 'Hello');
    });

    test('clamps an out-of-range rate before the engine', () async {
      installEngine();

      await service.speak('fast', baseCode: 'en', rate: 5.0);
      await service.speak('slow', baseCode: 'en', rate: 0.0);

      final List<double> rates = <double>[
        for (final MethodCall c in calls)
          if (c.method == 'setSpeechRate') c.arguments as double,
      ];
      expect(rates, <double>[2.0, 0.1]);
    });

    test('is a silent no-op when the engine is dead', () async {
      installEngine(dead: true);

      await service.speak('Halo', baseCode: 'id');

      expect(methodNames(), <String>['awaitSpeakCompletion']);
    });

    test('sets nothing for an unknown base code', () async {
      installEngine();

      await service.speak('?', baseCode: 'xx');

      expect(methodNames(), <String>['awaitSpeakCompletion']);
    });
  });

  group('stop / setRate / dead engine / provider', () {
    test('stop interrupts through the channel', () async {
      installEngine();

      await service.stop();

      expect(calls.single.method, 'stop');
      expect(calls.single.arguments, isNull);
    });

    test('setRate clamps into 0.1..2.0 before the engine call', () async {
      installEngine();

      await service.setRate(9.0);
      expect(calls.single.method, 'setSpeechRate');
      expect(calls.single.arguments, 2.0);

      await service.setRate(-1.0);
      expect(calls.last.method, 'setSpeechRate');
      expect(calls.last.arguments, 0.1);
    });

    test(
      'a dead engine degrades: not ready, empty, and no-op everywhere',
      () async {
        installEngine(dead: true);

        expect(await service.isReady(), isFalse);
        expect(await service.availableLanguages(), isEmpty);
        expect(await service.bestVoiceFor('id'), isNull);
        expect(await service.supportsLanguage('id'), isFalse);
        await service.speak('Halo', baseCode: 'id'); // never throws
        await service.stop(); // never throws
      },
    );

    test('the provider exposes a VoiceTtsService', () {
      final ProviderContainer container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(voiceTtsServiceProvider), isA<VoiceTtsService>());
    });
  });
}
