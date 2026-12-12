import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_language_commands.dart';
import 'package:zagents/services/voice_languages.dart';

void main() {
  group('languageSwitch family', () {
    test('Indonesian gunakan resolves id', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'Gunakan bahasa Indonesia.',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'id');
      expect(cmd.raw, 'Gunakan bahasa Indonesia.');
    });

    test('English please speak resolves en', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'Please speak English.',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'en');
    });

    test('Japanese X de hanashite resolves ja', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        '日本語で話してください。',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'ja');
    });

    test('Japanese X de onegaai resolves en for eigo', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand('英語でお願いします。');

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'en');
    });

    test('Mandarin qing shuo resolves zh for zhongwen and en for yingwen', () {
      final VoiceLanguageCommand zhongwen = parseVoiceLanguageCommand('请说中文');
      final VoiceLanguageCommand yingwen = parseVoiceLanguageCommand('请说英文');

      expect(zhongwen.type, VoiceLanguageCommandType.languageSwitch);
      expect(zhongwen.code, 'zh');
      expect(yingwen.type, VoiceLanguageCommandType.languageSwitch);
      expect(yingwen.code, 'en');
    });

    test('French parle and Spanish habla resolve fr and es', () {
      final VoiceLanguageCommand fr = parseVoiceLanguageCommand(
        'Parle français.',
      );
      final VoiceLanguageCommand es = parseVoiceLanguageCommand(
        'habla español',
      );

      expect(fr.type, VoiceLanguageCommandType.languageSwitch);
      expect(fr.code, 'fr');
      expect(es.type, VoiceLanguageCommandType.languageSwitch);
      expect(es.code, 'es');
    });

    test('Indonesian pakai resolves ko for bahasa korea', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'Pakai bahasa korea',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'ko');
    });

    test('Mandarin yong X huida resolves zh', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand('用中文回答');

      expect(cmd.type, VoiceLanguageCommandType.languageSwitch);
      expect(cmd.code, 'zh');
    });

    test('English use and talk resolve de and it', () {
      final VoiceLanguageCommand de = parseVoiceLanguageCommand('use german');
      final VoiceLanguageCommand it = parseVoiceLanguageCommand('talk italian');

      expect(de.type, VoiceLanguageCommandType.languageSwitch);
      expect(de.code, 'de');
      expect(it.type, VoiceLanguageCommandType.languageSwitch);
      expect(it.code, 'it');
    });
  });

  group('languageSwitchAnswer family', () {
    test('answer in japanese resolves ja', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'answer in japanese',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(cmd.code, 'ja');
    });

    test('Indonesian jawab dalam bahasa resolves en for inggris', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'jawab dalam bahasa inggris',
      );

      expect(cmd.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(cmd.code, 'en');
    });

    test('Japanese X de kotaete resolves en for eigo', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand('英語で答えて');

      expect(cmd.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(cmd.code, 'en');
    });

    test('Spanish responde en and English reply in resolve es and ko', () {
      final VoiceLanguageCommand es = parseVoiceLanguageCommand(
        'responde en español',
      );
      final VoiceLanguageCommand ko = parseVoiceLanguageCommand(
        'reply in korean',
      );

      expect(es.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(es.code, 'es');
      expect(ko.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(ko.code, 'ko');
    });
  });

  group('translationMode family', () {
    test('translate what I say into English resolves en', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'translate what I say into English',
      );

      expect(cmd.type, VoiceLanguageCommandType.translationMode);
      expect(cmd.code, 'en');
    });

    test('translate everything I say to Japanese resolves ja', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'translate everything I say to Japanese',
      );

      expect(cmd.type, VoiceLanguageCommandType.translationMode);
      expect(cmd.code, 'ja');
    });

    test('Indonesian terjemahkan semua resolves ja for bahasa jepang', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'terjemahkan semua yang saya bilang ke bahasa jepang',
      );

      expect(cmd.type, VoiceLanguageCommandType.translationMode);
      expect(cmd.code, 'ja');
    });

    test('Japanese tsuni resolves en for eigo', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand('常に英語に翻訳して');

      expect(cmd.type, VoiceLanguageCommandType.translationMode);
      expect(cmd.code, 'en');
    });

    test('stop translating and berhenti menerjemahkan turn OFF, code null', () {
      final VoiceLanguageCommand stop = parseVoiceLanguageCommand(
        'stop translating',
      );
      final VoiceLanguageCommand berhenti = parseVoiceLanguageCommand(
        'berhenti menerjemahkan',
      );

      expect(stop.type, VoiceLanguageCommandType.translationMode);
      expect(stop.code, isNull);
      expect(berhenti.type, VoiceLanguageCommandType.translationMode);
      expect(berhenti.code, isNull);
    });
  });

  group('translateOnce family', () {
    test('translate this into Indonesian resolves id', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'translate this into Indonesian',
      );

      expect(cmd.type, VoiceLanguageCommandType.translateOnce);
      expect(cmd.code, 'id');
    });

    test('Indonesian terjemahkan ini resolves ja for bahasa jepang', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'terjemahkan ini ke bahasa jepang',
      );

      expect(cmd.type, VoiceLanguageCommandType.translateOnce);
      expect(cmd.code, 'ja');
    });

    test('Japanese kore wo and English translate that resolve ja and ko', () {
      final VoiceLanguageCommand ja = parseVoiceLanguageCommand('これを日本語に翻訳して');
      final VoiceLanguageCommand ko = parseVoiceLanguageCommand(
        'translate that to korean',
      );

      expect(ja.type, VoiceLanguageCommandType.translateOnce);
      expect(ja.code, 'ja');
      expect(ko.type, VoiceLanguageCommandType.translateOnce);
      expect(ko.code, 'ko');
    });
  });

  group('autoMode family', () {
    test('automatic language and match my language resolve autoMode', () {
      final VoiceLanguageCommand auto = parseVoiceLanguageCommand(
        'automatic language',
      );
      final VoiceLanguageCommand match = parseVoiceLanguageCommand(
        'match my language',
      );

      expect(auto.type, VoiceLanguageCommandType.autoMode);
      expect(auto.code, isNull);
      expect(match.type, VoiceLanguageCommandType.autoMode);
      expect(match.code, isNull);
    });

    test('Indonesian and Japanese auto forms resolve autoMode', () {
      final VoiceLanguageCommand bahasa = parseVoiceLanguageCommand(
        'bahasa otomatis',
      );
      final VoiceLanguageCommand jawab = parseVoiceLanguageCommand(
        'jawab otomatis',
      );
      final VoiceLanguageCommand jidou = parseVoiceLanguageCommand('自動で');

      expect(bahasa.type, VoiceLanguageCommandType.autoMode);
      expect(jawab.type, VoiceLanguageCommandType.autoMode);
      expect(jidou.type, VoiceLanguageCommandType.autoMode);
    });
  });

  group('negatives', () {
    test('unknown language names yield none', () {
      final VoiceLanguageCommand martian = parseVoiceLanguageCommand(
        'speak Martian',
      );
      final VoiceLanguageCommand mars = parseVoiceLanguageCommand(
        'gunakan bahasa mars',
      );

      expect(martian.type, VoiceLanguageCommandType.none);
      expect(martian.code, isNull);
      expect(mars.type, VoiceLanguageCommandType.none);
    });

    test('question forms about languages yield none', () {
      final VoiceLanguageCommand what = parseVoiceLanguageCommand(
        'what languages do you speak',
      );
      final VoiceLanguageCommand doYou = parseVoiceLanguageCommand(
        'do you speak french',
      );

      expect(what.type, VoiceLanguageCommandType.none);
      expect(doYou.type, VoiceLanguageCommandType.none);
    });

    test('speak louder english words is not a switch', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        'can you speak louder english words',
      );

      expect(cmd.type, VoiceLanguageCommandType.none);
      expect(cmd.code, isNull);
    });

    test('bare translate and plain tasks yield none', () {
      final VoiceLanguageCommand bare = parseVoiceLanguageCommand('translate');
      final VoiceLanguageCommand task = parseVoiceLanguageCommand(
        'tolong buatkan aplikasi dashboard',
      );

      expect(bare.type, VoiceLanguageCommandType.none);
      expect(task.type, VoiceLanguageCommandType.none);
    });
  });

  group('tolerance', () {
    test('case-insensitive across scripts', () {
      final VoiceLanguageCommand en = parseVoiceLanguageCommand(
        'SPEAK ENGLISH',
      );
      final VoiceLanguageCommand ja = parseVoiceLanguageCommand(
        'ANSWER IN JAPANESE',
      );
      final VoiceLanguageCommand id = parseVoiceLanguageCommand(
        'GUNAKAN BAHASA INDONESIA',
      );

      expect(en.type, VoiceLanguageCommandType.languageSwitch);
      expect(en.code, 'en');
      expect(ja.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(ja.code, 'ja');
      expect(id.type, VoiceLanguageCommandType.languageSwitch);
      expect(id.code, 'id');
    });

    test('trailing punctuation is tolerated', () {
      final VoiceLanguageCommand en = parseVoiceLanguageCommand(
        'Speak English!',
      );
      final VoiceLanguageCommand ja = parseVoiceLanguageCommand('日本語で話してください！');
      final VoiceLanguageCommand answer = parseVoiceLanguageCommand(
        'answer in japanese.',
      );

      expect(en.type, VoiceLanguageCommandType.languageSwitch);
      expect(en.code, 'en');
      expect(ja.type, VoiceLanguageCommandType.languageSwitch);
      expect(ja.code, 'ja');
      expect(answer.type, VoiceLanguageCommandType.languageSwitchAnswer);
      expect(answer.code, 'ja');
    });

    test('empty and whitespace-only transcripts yield none', () {
      expect(parseVoiceLanguageCommand('').type, VoiceLanguageCommandType.none);
      expect(
        parseVoiceLanguageCommand('   ').type,
        VoiceLanguageCommandType.none,
      );
    });

    test('raw keeps the transcript verbatim', () {
      final VoiceLanguageCommand cmd = parseVoiceLanguageCommand(
        '  Terjemahkan ini ke bahasa Jepang.  ',
      );

      expect(cmd.type, VoiceLanguageCommandType.translateOnce);
      expect(cmd.code, 'ja');
      expect(cmd.raw, '  Terjemahkan ini ke bahasa Jepang.  ');
    });
  });

  group('name resolution map', () {
    test('every mapped name resolves to a registry base code', () {
      for (final MapEntry<String, String> entry
          in kVoiceLanguageNameToCode.entries) {
        expect(
          kVoiceLanguageCodes,
          contains(entry.value),
          reason: '${entry.key} -> ${entry.value}',
        );
      }
    });

    test('keys are lowercase and the bilingual aliases agree', () {
      expect(kVoiceLanguageNameToCode, hasLength(86));
      for (final String key in kVoiceLanguageNameToCode.keys) {
        expect(key, key.toLowerCase(), reason: key);
      }
      expect(kVoiceLanguageNameToCode['日本語'], 'ja');
      expect(kVoiceLanguageNameToCode['英語'], 'en');
      expect(kVoiceLanguageNameToCode['英文'], 'en');
      expect(kVoiceLanguageNameToCode['bahasa inggris'], 'en');
      expect(kVoiceLanguageNameToCode['中文'], 'zh');
      expect(kVoiceLanguageNameToCode['kiswahili'], 'sw');
    });
  });
}
