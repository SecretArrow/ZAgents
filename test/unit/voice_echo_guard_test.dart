import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/voice_echo_guard.dart';

/// v1.60.0 — the voice call's self-audio shield: while the reply is
/// being spoken (and briefly after), the mic over the speaker hears
/// the call's own voice. A transcript that is the spoken text — whole,
/// in fragments, or garbled — must be DROPPED (never a turn the agent
/// would answer itself with), and everything else must pass so the
/// barge-in still works. The clock is injected, so the tail window is
/// driven by hand.
void main() {
  group('VoiceEchoGuard', () {
    test('recognizer noise (empty transcripts) is always swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      expect(guard.swallows(''), isTrue);
      expect(guard.swallows('   '), isTrue);
      expect(guard.swallows(' ... !! '), isTrue);
    });

    test('before anything was ever spoken nothing is an echo', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      expect(guard.swallows('halo?'), isFalse);
    });

    test('a clean echo during speaking is swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan aplikasinya sekarang.');
      expect(guard.swallows('baik saya buatkan aplikasinya sekarang'), isTrue);
      guard.finishedSpeaking();
    });

    test('a fragment of the reply during speaking is swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan aplikasinya sekarang.');
      expect(guard.swallows('aplikasinya sekarang'), isTrue);
      expect(guard.swallows('baik'), isTrue);
      guard.finishedSpeaking();
    });

    test('a split-word seam garble is swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan.');
      expect(guard.swallows('saya buat kan'), isTrue);
      expect(guard.swallows('kan'), isTrue);
      expect(guard.swallows('buat kan'), isTrue);
      guard.finishedSpeaking();
    });

    test('a stray one-syllable fragment during speaking is swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan.');
      expect(guard.swallows('uh'), isTrue);
      guard.finishedSpeaking();
    });

    test('different speech during speaking is NOT swallowed (barge-in)', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan aplikasinya sekarang.');
      expect(guard.swallows('tolong buatkan yang lain'), isFalse);
      expect(guard.swallows('sudah selesai kan'), isFalse);
      expect(guard.swallows('iya'), isFalse);
      guard.finishedSpeaking();
    });

    test(
      'an echo inside the tail window is swallowed; later speech passes',
      () {
        int clock = 0;
        final VoiceEchoGuard guard = VoiceEchoGuard(
          tailWindow: const Duration(milliseconds: 500),
          nowMicros: () => clock,
        );
        guard.beganSpeaking('Sudah saya kerjakan.');
        guard.finishedSpeaking();

        clock = 400 * 1000;
        expect(guard.swallows('sudah saya kerjakan'), isTrue);

        clock = 600 * 1000;
        expect(guard.swallows('sudah saya kerjakan'), isFalse);
      },
    );

    test('a garbled whole-reply echo is swallowed', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan.');
      expect(guard.swallows('baik saya buat kan'), isTrue);
      guard.finishedSpeaking();
    });

    test('a Chinese reply echoes are swallowed too (unicode words)', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('好的，我马上做。');
      expect(guard.swallows('好的，我马上做。'), isTrue);
      expect(guard.swallows('我马上做'), isTrue);
      guard.finishedSpeaking();
    });

    // v1.71.0 — the tail window is mutable so the controller can scale
    // it with the configured silence threshold (the echo final flushes
    // ~pauseFor AFTER the last partial; a fixed 2s window let it slip
    // past at thresholds >= 2.5s — the self-talk spiral).
    test('setTailWindow narrows and widens the swallow window', () {
      final VoiceEchoGuard guard = VoiceEchoGuard();
      guard.beganSpeaking('Baik, saya buatkan.');
      guard.finishedSpeaking();
      // Immediately after: the DEFAULT 2s window is still active.
      expect(guard.swallows('baik saya buatkan'), isTrue);
      // Narrow to zero: the same transcript now passes.
      guard.setTailWindow(Duration.zero);
      expect(guard.swallows('baik saya buatkan'), isFalse);
      // Widen again (a silence-threshold-scaled window): swallowed once
      // more — the mechanism the controller uses to cover the
      // recognizer's pauseFor flush delay.
      guard.setTailWindow(const Duration(hours: 1));
      expect(guard.tailWindow, const Duration(hours: 1));
      expect(guard.swallows('baik saya buatkan'), isTrue);
    });
  });
}
