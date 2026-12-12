import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/opencode_approval.dart';
import 'package:zagents/services/voice_prompt_builder.dart';

void main() {
  group('voiceChatPromptBlock', () {
    test('auto mode names the user language', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'id'),
      );

      expect(block, contains('Indonesian'));
      expect(block, contains('Bahasa Indonesia'));
    });

    test('pinned mode names the pinned response language', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'id', responseLanguage: 'es'),
      );

      expect(block, contains('Indonesian'));
      expect(block, contains('Spanish'));
    });

    test('carries the code-switching clause', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'en'),
      );

      expect(block, contains('mix languages mid-sentence'));
      expect(block, contains('never demand one language'));
    });

    test('carries the identifier-preservation clause', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'en'),
      );

      expect(block, contains('never translate'));
      expect(block, contains('file names'));
      expect(block, contains('commands'));
      expect(block, contains('verbatim'));
    });

    test('omits the translation clause without a target', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'id'),
      );

      expect(block.contains('Translation:'), isFalse);
    });

    test('adds the translation clause naming the target', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'id', translationTarget: 'ja'),
      );

      expect(block, contains('Translation:'));
      expect(block, contains('Japanese'));
    });

    test('an unknown user language degrades to English', () {
      final String block = voiceChatPromptBlock(
        const VoicePromptSpec(userLanguage: 'xx'),
      );

      expect(block, contains('English'));
      expect(block.contains('xx'), isFalse);
    });

    test('equal specs build byte-for-byte equal blocks', () {
      const VoicePromptSpec spec = VoicePromptSpec(userLanguage: 'id');

      expect(voiceChatPromptBlock(spec), voiceChatPromptBlock(spec));
    });
  });

  group('voiceExecutionPromptBlock', () {
    test('pins the user language and the English internal rule', () {
      final String block = voiceExecutionPromptBlock(userLanguage: 'id');

      expect(block, contains('Indonesian'));
      expect(block, contains('stay in English'));
    });

    test('keeps the ZAGENTS marker preservation sentence', () {
      final String block = voiceExecutionPromptBlock(userLanguage: 'id');

      expect(block, contains('ZAGENTS'));
      expect(block, contains('never translated'));
    });

    test('an unknown user language degrades to English', () {
      final String block = voiceExecutionPromptBlock(userLanguage: 'zz');

      expect(block, contains('English'));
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

  group('voiceExecutionObjective', () {
    test('composes language block, protocol and objective in order', () {
      final String out = voiceExecutionObjective(
        userLanguage: 'id',
        objective: 'Add the login screen and verify it builds',
      );
      final int blockAt = out.indexOf(
        voiceExecutionPromptBlock(userLanguage: 'id'),
      );
      final int markerAt = out.indexOf('ZAGENTS-COMPLETE:');
      final int objectiveAt = out.indexOf('Add the login screen');

      expect(blockAt, 0);
      expect(markerAt, greaterThan(blockAt));
      expect(objectiveAt, greaterThan(markerAt));
      expect(out, contains(openCodeTaskProtocolHeader()));
    });

    test('keeps a multi-line objective intact', () {
      const String objective =
          'Fix the failing widget test.\n'
          'Then run flutter test and report the result.';
      final String out = voiceExecutionObjective(
        userLanguage: 'id',
        objective: objective,
      );

      expect(out.contains(objective), isTrue);
      expect(out.endsWith(objective), isTrue);
    });

    test('deterministic for equal arguments', () {
      expect(
        voiceExecutionObjective(userLanguage: 'id', objective: 'ship it'),
        voiceExecutionObjective(userLanguage: 'id', objective: 'ship it'),
      );
    });
  });
}
