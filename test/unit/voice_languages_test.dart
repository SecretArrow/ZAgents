/// v1.58.0 — contract tests for the multilingual voice language registry
/// (lib/services/voice_languages.dart). The registry is pure data, so the
/// whole suite runs headless — no plugins, no platform channels.
///
///  1. registry integrity — full row count, populated fields, the
///     'xx-XX' ttsLocale shape, non-empty sttLocale, mandated base codes;
///  2. kVoiceLanguageCodes deduplication with registry order preserved;
///  3. voiceLanguageByCode — exact, case-insensitive, miss, whitespace;
///  4. voiceLanguagesOfBase — regional row grouping;
///  5. voiceLanguageByEngineLocale — dash/underscore tolerance,
///     script-suffixed ids, region-qualified rows, Cantonese 'zh-HK';
///  6. voiceLanguagesSupportedBy — registry-ordered intersection;
///  7. kVoiceLanguagesNeutral — one row per base code, first row wins;
///  8. isKnownVoiceLanguage — membership checks.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_languages.dart';

/// The base codes the v1.58.0 voice system promises to know a priori.
const List<String> kMandatedBaseCodes = <String>[
  'id',
  'en',
  'ms',
  'ja',
  'ko',
  'zh',
  'yue',
  'th',
  'vi',
  'fil',
  'hi',
  'bn',
  'ur',
  'ar',
  'es',
  'fr',
  'de',
  'pt',
  'it',
  'nl',
  'ru',
  'uk',
  'pl',
  'tr',
  'sv',
  'nb',
  'da',
  'fi',
  'el',
  'ro',
  'cs',
  'he',
  'fa',
  'sw',
  'ta',
  'te',
  'ne',
  'pa',
  'si',
];

void main() {
  group('registry integrity', () {
    test('holds the full table — 42 rows over 39 base codes', () {
      // zh, es and pt each carry one extra regional row (39 + 3 = 42).
      expect(kVoiceLanguages, hasLength(42));
      final int distinct = <String>{
        for (final VoiceLanguage l in kVoiceLanguages) l.code,
      }.length;
      expect(distinct, 39);
    });

    test('every row is fully populated', () {
      for (final VoiceLanguage l in kVoiceLanguages) {
        expect(l.code, isNotEmpty, reason: 'code of ${l.englishName}');
        expect(l.nativeName, isNotEmpty);
        expect(l.englishName, isNotEmpty);
        expect(l.ttsLocale, isNotEmpty);
        expect(l.sttLocale, isNotEmpty);
      }
    });

    test('every ttsLocale is xx-XX shaped and sttLocale non-empty', () {
      final RegExp shape = RegExp(r'^[a-z]{2,3}-[A-Za-z]{2}$');
      for (final VoiceLanguage l in kVoiceLanguages) {
        expect(
          shape.hasMatch(l.ttsLocale),
          isTrue,
          reason: 'bad ttsLocale ${l.ttsLocale} on ${l.code}',
        );
        expect(l.sttLocale, isNotEmpty);
      }
    });

    test('contains every mandated base code', () {
      final Set<String> present = <String>{
        for (final VoiceLanguage l in kVoiceLanguages) l.code,
      };
      for (final String code in kMandatedBaseCodes) {
        expect(present.contains(code), isTrue, reason: 'missing $code');
      }
      expect(present.length, kMandatedBaseCodes.length);
    });
  });

  group('kVoiceLanguageCodes', () {
    test('deduplicates base codes preserving registry order', () {
      final List<String> firstSeen = <String>[];
      for (final VoiceLanguage l in kVoiceLanguages) {
        if (!firstSeen.contains(l.code)) firstSeen.add(l.code);
      }
      expect(kVoiceLanguageCodes, firstSeen);
      expect(kVoiceLanguageCodes.toSet().length, kVoiceLanguageCodes.length);
    });
  });

  group('voiceLanguageByCode', () {
    test('exact hit', () {
      final VoiceLanguage? row = voiceLanguageByCode('id');
      expect(row, isNotNull);
      expect(row!.code, 'id');
      expect(row.nativeName, 'Bahasa Indonesia');
    });

    test('case-insensitive hit', () {
      final VoiceLanguage? row = voiceLanguageByCode('ID');
      expect(row?.code, 'id');
      expect(row?.englishName, 'Indonesian');
    });

    test('miss returns null', () {
      expect(voiceLanguageByCode('xx'), isNull);
      expect(voiceLanguageByCode(''), isNull);
    });

    test('whitespace tolerated', () {
      expect(voiceLanguageByCode('  id  ')?.code, 'id');
      expect(voiceLanguageByCode('\tYUE\n')?.code, 'yue');
    });
  });

  group('voiceLanguagesOfBase', () {
    test('zh groups the CN and TW rows', () {
      final List<VoiceLanguage> rows = voiceLanguagesOfBase('zh');
      expect(rows, hasLength(2));
      expect(rows.map((VoiceLanguage l) => l.region).toList(), <String>[
        'CN',
        'TW',
      ]);
    });

    test('en is a single neutral row', () {
      final List<VoiceLanguage> rows = voiceLanguagesOfBase('en');
      expect(rows, hasLength(1));
      expect(rows.single.region, '');
    });
  });

  group('voiceLanguageByEngineLocale', () {
    test('dash and underscore engine ids resolve to the base row', () {
      expect(voiceLanguageByEngineLocale('id-ID')?.code, 'id');
      expect(voiceLanguageByEngineLocale('id_ID')?.code, 'id');
      expect(voiceLanguageByEngineLocale('en-US')?.code, 'en');
    });

    test('script-suffixed stt id keeps the region row', () {
      final VoiceLanguage? row = voiceLanguageByEngineLocale('zh_CN_#Hans');
      expect(row?.code, 'zh');
      expect(row?.region, 'CN');
    });

    test('pt-BR resolves to the Brazil row, not the Portugal row', () {
      final VoiceLanguage? row = voiceLanguageByEngineLocale('pt-BR');
      expect(row?.code, 'pt');
      expect(row?.region, 'BR');
      expect(row?.ttsLocale, 'pt-BR');
      expect(row, isNot(equals(voiceLanguagesOfBase('pt').last)));
    });

    test('unknown locale returns null', () {
      expect(voiceLanguageByEngineLocale('xx-XX'), isNull);
      expect(voiceLanguageByEngineLocale(''), isNull);
    });

    test('bare base code resolves to the language row', () {
      final VoiceLanguage? row = voiceLanguageByEngineLocale('fr');
      expect(row?.code, 'fr');
      expect(row?.region, '');
    });

    test('exact zh-HK hit lands on the Cantonese row', () {
      expect(voiceLanguageByEngineLocale('zh-HK')?.code, 'yue');
      expect(voiceLanguageByEngineLocale('zh-HK')?.region, 'HK');
      expect(voiceLanguageByEngineLocale('zh_HK_#Hant')?.code, 'yue');
    });
  });

  group('voiceLanguagesSupportedBy', () {
    test('intersection follows registry order', () {
      final List<VoiceLanguage> rows = voiceLanguagesSupportedBy(<String>{
        'pt',
        'zh',
        'id',
      });
      expect(
        rows.map((VoiceLanguage l) => '${l.code}:${l.region}').toList(),
        <String>['id:', 'zh:CN', 'zh:TW', 'pt:BR', 'pt:PT'],
      );
    });

    test('empty engine set yields the empty list', () {
      expect(voiceLanguagesSupportedBy(<String>{}), isEmpty);
    });

    test('codes without a registry row are ignored', () {
      final List<VoiceLanguage> rows = voiceLanguagesSupportedBy(<String>{
        'id',
        'xx',
        'zz',
      });
      expect(rows, hasLength(1));
      expect(rows.single.code, 'id');
    });

    test('engine codes match case-insensitively', () {
      final List<VoiceLanguage> rows = voiceLanguagesSupportedBy(<String>{
        'ID',
        'ZH',
      });
      expect(rows, hasLength(3)); // id, zh-CN, zh-TW.
    });
  });

  group('kVoiceLanguagesNeutral', () {
    test('one row per base code, first row wins', () {
      expect(kVoiceLanguagesNeutral, hasLength(kVoiceLanguageCodes.length));
      final List<String> codes = <String>[
        for (final VoiceLanguage l in kVoiceLanguagesNeutral) l.code,
      ];
      expect(codes.toSet().length, codes.length);
      final VoiceLanguage zh = kVoiceLanguagesNeutral.firstWhere(
        (VoiceLanguage l) => l.code == 'zh',
      );
      expect(zh.region, 'CN');
      expect(zh.ttsLocale, 'zh-CN');
      final VoiceLanguage pt = kVoiceLanguagesNeutral.firstWhere(
        (VoiceLanguage l) => l.code == 'pt',
      );
      expect(pt.region, 'BR');
    });
  });

  group('isKnownVoiceLanguage', () {
    test('true for registry codes', () {
      expect(isKnownVoiceLanguage('id'), isTrue);
      expect(isKnownVoiceLanguage('zh'), isTrue);
      expect(isKnownVoiceLanguage('si'), isTrue);
    });

    test('case and whitespace tolerant', () {
      expect(isKnownVoiceLanguage('ID'), isTrue);
      expect(isKnownVoiceLanguage(' yue '), isTrue);
    });

    test('false for unknown codes', () {
      expect(isKnownVoiceLanguage('xx'), isFalse);
      expect(isKnownVoiceLanguage(''), isFalse);
    });
  });
}
