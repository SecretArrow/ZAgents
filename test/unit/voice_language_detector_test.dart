import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_language_detector.dart';
import 'package:zagents/services/voice_languages.dart';

void main() {
  group('detectVoiceLanguage script routing', () {
    test('kana-only text routes to Japanese at 0.95', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'こんにちは、新しいフォルダーを作ってください',
      );

      expect(guess?.code, 'ja');
      expect(guess?.confidence, 0.95);
    });

    test('kana outranks han when both are present', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage('日本語テキスト');

      expect(guess?.code, 'ja');
      expect(guess?.confidence, 0.95);
    });

    test('pure han routes to Chinese', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage('请帮我创建一个新文件夹');

      expect(guess?.code, 'zh');
    });

    test('hangul routes to Korean', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage('새 폴더를 만들어 주세요');

      expect(guess?.code, 'ko');
    });

    test('thai routes to Thai', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'กรุณาสร้างโฟลเดอร์ใหม่',
      );

      expect(guess?.code, 'th');
    });

    test('devanagari routes to Hindi', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'कृपया एक नया फोल्डर बनाएं',
      );

      expect(guess?.code, 'hi');
    });

    test('arabic without the urdu letters routes to Arabic', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'من فضلك أنشئ مجلدا جديدا',
      );

      expect(guess?.code, 'ar');
    });

    test('urdu-only letters reroute the arabic script to Urdu', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'براہ کرم ایک نیا فولڈر بنائیں',
      );

      expect(guess?.code, 'ur');
    });

    test('hebrew routes to Hebrew', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'בבקשה צור תיקיה חדשה',
      );

      expect(guess?.code, 'he');
    });

    test('greek routes to Greek', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'δημιούργησε έναν νέο φάκελο παρακαλώ',
      );

      expect(guess?.code, 'el');
    });

    test('plain cyrillic routes to Russian', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'пожалуйста создай новую папку',
      );

      expect(guess?.code, 'ru');
    });

    test('ukrainian markers route cyrillic to Ukrainian', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'будь ласка створи нову папку і скопіюй файл для проєкту',
      );

      expect(guess?.code, 'uk');
    });

    test('tamil routes to Tamil', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'ஒரு புதிய கோப்பை உருவாக்கவும்',
      );

      expect(guess?.code, 'ta');
    });

    test('sinhala routes to Sinhala', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'කරුණාකර නව ගොනුවක් සාදන්න',
      );

      expect(guess?.code, 'si');
    });

    test('gurmukhi routes to Punjabi', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'ਕਿਰਪਾ ਕਰਕੇ ਇੱਕ ਨਵਾਂ ਫੋਲਡਰ ਬਣਾਓ',
      );

      expect(guess?.code, 'pa');
    });
  });

  group('detectVoiceLanguage latin scoring', () {
    test('indonesian stopwords beat nothing else', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'tolong buatkan aplikasi dashboard',
      );

      expect(guess?.code, 'id');
      expect(guess?.confidence, greaterThan(0.4));
      expect(guess?.confidence, lessThanOrEqualTo(0.9));
    });

    test('english stopwords win on an english request', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'please create a folder for the project',
      );

      expect(guess?.code, 'en');
      expect(guess?.confidence, greaterThan(0.4));
    });

    test('malay-only markers beat the shared id words', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'saya tak boleh buat fail baru kerana sangat susah',
      );

      expect(guess?.code, 'ms');
    });

    test('spanish stopwords and accents win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'puedes crear una carpeta para el proyecto',
      );

      expect(guess?.code, 'es');
    });

    test('french accents carry créer un dossier pour le projet', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'créer un dossier pour le projet',
      );

      expect(guess?.code, 'fr');
    });

    test('german stopwords plus umlaut win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'erstelle einen ordner für das projekt',
      );

      expect(guess?.code, 'de');
    });

    test('portuguese você and para win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'você pode criar uma pasta para o projeto',
      );

      expect(guess?.code, 'pt');
    });

    test('dutch stopwords win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'kun je een nieuwe map maken voor het project',
      );

      expect(guess?.code, 'nl');
    });

    test('turkish diacritics push the score', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'lütfen bir klasör oluştur ve adını değiştir',
      );

      expect(guess?.code, 'tr');
    });

    test('vietnamese tone marks win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'tôi muốn tạo một thư mục mới cho dự án',
      );

      expect(guess?.code, 'vi');
    });

    test('filipino ang/ng/sa win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'gumawa ng bagong folder para sa akin',
      );

      expect(guess?.code, 'fil');
    });

    test('swahili stopwords win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'tafadhali unaweza kuunda folda mpya kwa hii',
      );

      expect(guess?.code, 'sw');
    });

    test('swedish stopwords plus ö win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'kan du skapa en ny mapp för projektet tack',
      );

      expect(guess?.code, 'sv');
    });

    test('danish venligst beats norwegian vennligst', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'kan du oprette en ny mappe venligst tak og ikke slette den',
      );

      expect(guess?.code, 'da');
    });

    test('norwegian vennligst beats danish venligst', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'kan du opprette en ny mappe vennligst tak og ikke slette den',
      );

      expect(guess?.code, 'nb');
    });

    test('a danish/norwegian tie degrades to 0.4 confidence', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'kan du lave en ny mappe tak',
      );

      expect(guess?.code, 'da');
      expect(guess?.confidence, 0.4);
    });

    test('finnish stopwords win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'voi luoda uuden kansion kiitos',
      );

      expect(guess?.code, 'fi');
    });

    test('polish ż and ę carry the score', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'czy możesz stworzyć nowy folder dla projektu proszę',
      );

      expect(guess?.code, 'pl');
    });

    test('romanian poți and vă rog win', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'poți crea un folder nou pentru proiect vă rog',
      );

      expect(guess?.code, 'ro');
    });

    test('czech ř and ž carry the score', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'můžete prosím vytvořit novou složku pro projekt',
      );

      expect(guess?.code, 'cs');
    });
  });

  group('detectVoiceLanguage mixed and degenerate transcripts', () {
    test('a code-switch resolves to the dominant stopword side', () {
      final VoiceLanguageGuess? guess = detectVoiceLanguage(
        'Tolong create folder baru di project ini',
      );

      expect(guess?.code, 'id');
    });

    test('a two-letter utterance is too short to guess', () {
      expect(detectVoiceLanguage('ok'), isNull);
    });

    test('a pure technical utterance has no stopwords anywhere', () {
      expect(detectVoiceLanguage('git push origin main'), isNull);
    });

    test('empty, whitespace and punctuation-only transcripts are null', () {
      expect(detectVoiceLanguage(''), isNull);
      expect(detectVoiceLanguage('   \n\t '), isNull);
      expect(detectVoiceLanguage('!!! ??? ...'), isNull);
    });

    test('every battery guess names a language in the registry', () {
      const List<(String, String)> battery = <(String, String)>[
        ('こんにちは、新しいフォルダーを作ってください', 'ja'),
        ('日本語テキスト', 'ja'),
        ('请帮我创建一个新文件夹', 'zh'),
        ('새 폴더를 만들어 주세요', 'ko'),
        ('กรุณาสร้างโฟลเดอร์ใหม่', 'th'),
        ('कृपया एक नया फोल्डर बनाएं', 'hi'),
        ('من فضلك أنشئ مجلدا جديدا', 'ar'),
        ('براہ کرم ایک نیا فولڈر بنائیں', 'ur'),
        ('בבקשה צור תיקיה חדשה', 'he'),
        ('δημιούργησε έναν νέο φάκελο παρακαλώ', 'el'),
        ('пожалуйста создай новую папку', 'ru'),
        ('будь ласка створи нову папку і скопіюй файл для проєкту', 'uk'),
        ('ஒரு புதிய கோப்பை உருவாக்கவும்', 'ta'),
        ('කරුණාකර නව ගොනුවක් සාදන්න', 'si'),
        ('ਕਿਰਪਾ ਕਰਕੇ ਇੱਕ ਨਵਾਂ ਫੋਲਡਰ ਬਣਾਓ', 'pa'),
        ('tolong buatkan aplikasi dashboard', 'id'),
        ('please create a folder for the project', 'en'),
        ('saya tak boleh buat fail baru kerana sangat susah', 'ms'),
        ('créer un dossier pour le projet', 'fr'),
        ('tolong create folder baru di project ini', 'id'),
      ];

      for (final (String transcript, String expected) in battery) {
        final VoiceLanguageGuess? guess = detectVoiceLanguage(transcript);
        expect(guess, isNotNull, reason: 'no guess for: $transcript');
        expect(guess?.code, expected, reason: transcript);
        expect(
          kVoiceLanguageCodes.contains(guess?.code),
          isTrue,
          reason: '${guess?.code} is not a registry code',
        );
      }
    });
  });

  group('VoiceLanguageConsensus', () {
    test('current() is null before enough evidence accumulates', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();

      expect(consensus.current(), isNull);
      final VoiceLanguageGuess? pending = consensus.observe(
        'tolong buatkan aplikasi dashboard',
      );

      expect(pending?.code, 'id');
      expect(consensus.current(), isNull);
    });

    test('two consecutive agreeing turns settle the session language', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();

      consensus.observe('tolong buatkan aplikasi dashboard');
      final VoiceLanguageGuess? settled = consensus.observe(
        'tolong buatkan folder baru untuk saya',
      );

      expect(consensus.current(), 'id');
      expect(settled?.code, 'id');
    });

    test('a single foreign turn never flips the session language', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();
      consensus.observe('tolong buatkan aplikasi dashboard');
      consensus.observe('tolong buatkan folder baru untuk saya');

      final VoiceLanguageGuess? afterForeign = consensus.observe(
        'please create a folder for the project',
      );

      expect(afterForeign?.code, 'id');
      expect(consensus.current(), 'id');
    });

    test('two consecutive foreign turns flip the session language', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();
      consensus.observe('tolong buatkan aplikasi dashboard');
      consensus.observe('tolong buatkan folder baru untuk saya');
      consensus.observe('please create a folder for the project');

      consensus.observe('can you create the folder for my project');

      expect(consensus.current(), 'en');
    });

    test('null turns keep the current language', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();
      consensus.observe('tolong buatkan aplikasi dashboard');
      consensus.observe('tolong buatkan folder baru untuk saya');

      consensus.observe('');
      consensus.observe('ok');
      consensus.observe('git push origin main');

      expect(consensus.current(), 'id');
    });

    test('three consecutive nulls clear the pending candidate', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();
      consensus.observe('tolong buatkan aplikasi dashboard');
      consensus.observe('tolong buatkan folder baru untuk saya');
      consensus.observe('please create a folder for the project');
      consensus.observe('');
      consensus.observe('ok');
      consensus.observe('git push origin main');

      consensus.observe('please create a folder for the project');

      expect(consensus.current(), 'id');
    });

    test('reset clears the language and the counters', () {
      final VoiceLanguageConsensus consensus = VoiceLanguageConsensus();
      consensus.observe('tolong buatkan aplikasi dashboard');
      consensus.observe('tolong buatkan folder baru untuk saya');
      expect(consensus.current(), 'id');

      consensus.reset();

      expect(consensus.current(), isNull);
      consensus.observe('please create a folder for the project');
      expect(consensus.current(), isNull);
      final VoiceLanguageGuess? pending = consensus.observe(
        'can you create the folder for my project',
      );

      expect(pending?.code, 'en');
      expect(consensus.current(), 'en');
    });
  });
}
