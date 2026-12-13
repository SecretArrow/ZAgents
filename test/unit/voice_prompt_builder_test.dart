import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_prompt_builder.dart';

/// v1.59.0 — the two builders the chat-anchored voice call uses:
/// [voiceReplyDirective] (appended to the chat run's system prompt) and
/// [voiceTranscriptRefinePrompt] (the AI-assisted processing call that
/// cleans the raw recognizer transcript before it lands in the chat).
void main() {
  group('voiceReplyDirective', () {
    test('auto mode names the user language', () {
      final String block = voiceReplyDirective(userLanguage: 'id');

      expect(block, contains('Indonesian'));
      expect(block, contains('Bahasa Indonesia'));
      expect(block, contains('v1.59.0'));
    });

    test('pinned mode names the pinned response language', () {
      final String block = voiceReplyDirective(
        userLanguage: 'id',
        responseLanguage: 'es',
      );

      expect(block, contains('Indonesian'));
      expect(block, contains('Spanish'));
    });

    test('carries the code-switching clause', () {
      final String block = voiceReplyDirective(userLanguage: 'en');

      expect(block, contains('mix languages mid-sentence'));
      expect(block, contains('never demand one language'));
    });

    test('carries the identifier-preservation clause', () {
      final String block = voiceReplyDirective(userLanguage: 'en');

      expect(block, contains('never translate'));
      expect(block, contains('file names'));
      expect(block, contains('commands'));
      expect(block, contains('verbatim'));
    });

    test('always carries the spoken-style clause (TTS reads the reply)',
        () {
      final String block = voiceReplyDirective(userLanguage: 'en');

      expect(block, contains('Voice style'));
      expect(block, contains('no markdown'));
    });

    test('omits the translation clause without a target', () {
      final String block = voiceReplyDirective(userLanguage: 'id');

      expect(block.contains('Translation:'), isFalse);
    });

    test('adds the translation clause naming the target', () {
      final String block = voiceReplyDirective(
        userLanguage: 'id',
        translationTarget: 'ja',
      );

      expect(block, contains('Translation:'));
      expect(block, contains('Japanese'));
    });

    test('a language change rides the switch notice', () {
      final String block = voiceReplyDirective(
        userLanguage: 'id',
        languageChanged: true,
      );

      expect(block, contains('Language switch'));
      expect(block, contains('Indonesian'));
      expect(
        block.contains('Language switch'),
        isTrue,
        reason: 'exactly one switch notice',
      );
    });

    test('no language-change notice by default', () {
      final String block = voiceReplyDirective(userLanguage: 'id');

      expect(block.contains('Language switch'), isFalse);
    });

    test('an unknown user language degrades to English', () {
      final String block = voiceReplyDirective(userLanguage: 'xx');

      expect(block, contains('English'));
      expect(block.contains('xx'), isFalse);
    });

    test('equal arguments build byte-for-byte equal blocks', () {
      expect(
        voiceReplyDirective(userLanguage: 'id', responseLanguage: 'es'),
        voiceReplyDirective(userLanguage: 'id', responseLanguage: 'es'),
      );
    });
  });

  group('voiceTranscriptRefinePrompt', () {
    test('names the utterance language', () {
      final String prompt = voiceTranscriptRefinePrompt(userLanguage: 'id');

      expect(prompt, contains('Indonesian'));
      expect(prompt, contains('Bahasa Indonesia'));
    });

    test('forbids translating, answering and commentary', () {
      final String prompt = voiceTranscriptRefinePrompt(userLanguage: 'en');

      expect(prompt, contains('Never translate'));
      expect(prompt, contains('never answer'));
      expect(prompt, contains('nothing else'));
    });

    test('demands the corrected utterance only', () {
      final String prompt = voiceTranscriptRefinePrompt(userLanguage: 'en');

      expect(prompt, contains('filler words'));
      expect(prompt, contains('mis-hearings'));
      expect(prompt, contains('corrected utterance'));
    });

    test('a null or unknown language degrades to English', () {
      final String prompt = voiceTranscriptRefinePrompt(userLanguage: null);

      expect(prompt, contains('English'));
      expect(
        voiceTranscriptRefinePrompt(userLanguage: 'zz'),
        contains('English'),
      );
    });

    test('deterministic for equal arguments', () {
      expect(
        voiceTranscriptRefinePrompt(userLanguage: 'id'),
        voiceTranscriptRefinePrompt(userLanguage: 'id'),
      );
    });
  });

  group('voiceLanguageSwitchNotice', () {
    test('names the new language', () {
      expect(voiceLanguageSwitchNotice('id'), contains('Indonesian'));
      expect(voiceLanguageSwitchNotice('id'), contains('Bahasa Indonesia'));
    });

    test('falls back to English for unknown codes', () {
      expect(voiceLanguageSwitchNotice('qq'), contains('English'));
    });
  });
}
