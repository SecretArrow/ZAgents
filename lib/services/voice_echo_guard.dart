/// v1.60.0 — the voice call's self-audio shield.
///
/// A two-way call keeps the mic open WHILE the reply is being spoken
/// (barge-in needs ears), and the phone speaker is exactly what the mic
/// hears next: without a shield the recognizer transcribes the
/// assistant's OWN voice into a final, the turn loop runs it as if the
/// user had said it, and the assistant starts answering itself — an
/// endless self-talk spiral instead of a conversation.
/// [VoiceEchoGuard] is the pure-logic gate the controller consults
/// before a settled transcript becomes a turn:
///
/// * while a reply is being spoken, and for [tailWindow] after it ends
///   (the recognizer flushes its last fragment late), a transcript
///   whose every word is part of the spoken text — or which is a close
///   garble of it — is dropped as self-audio;
/// * a stray one-word fragment during speaking is dropped too;
/// * speech that says something ELSE always passes: that is the
///   barge-in, the whole point of an open line;
/// * an empty transcript is recognizer noise and never a turn.
///
/// The one false drop is the user literally repeating the reply word
/// for word inside the window — the next utterance lands normally, so
/// the call loses one echo-like turn at worst and never loops.
// ignore_for_file: prefer_initializing_formals
class VoiceEchoGuard {
  // The _tailWindow field is MUTABLE via setTailWindow (v1.71.0), so
  // it cannot be an initializing formal.
  VoiceEchoGuard({
    Duration tailWindow = const Duration(milliseconds: 2000),
    this._nowMicros,
  }) : _tailWindow = tailWindow {
    _ownWatch.start();
  }

  /// How long after a reply ends a transcript may still be the line's
  /// own echo — the recognizer's late final flush after the speaker
  /// went quiet. Only echo-LIKE text is dropped, so a generous window
  /// is safe for the barge-in.
  ///
  /// v1.71.0 — MUTABLE: the recognizer flushes its last fragment
  /// ~[pauseFor] after the speaker goes quiet (the silence threshold),
  /// so the effective tail must track the user's configured threshold
  /// — a fixed 2 s window let the echo final slip past it at any
  /// setting ≥ 2.5 s and the assistant answered its own reply.
  Duration _tailWindow;

  /// Widens the post-utterance tail window so it always covers the
  /// recognizer's flush delay (silence threshold + slack).
  void setTailWindow(Duration window) {
    _tailWindow = window;
  }

  Duration get tailWindow => _tailWindow;

  final int Function()? _nowMicros;
  final Stopwatch _ownWatch = Stopwatch();

  String _spoken = '';
  bool _speaking = false;
  int _finishedAt = -1;

  /// Records the utterance the mouth is about to produce.
  void beganSpeaking(String text) {
    _spoken = _normalize(text);
    _speaking = true;
  }

  /// The mouth went quiet (utterance done, barge-in cut, call ended).
  void finishedSpeaking() {
    if (_speaking) {
      _finishedAt = _now();
    }
    _speaking = false;
  }

  /// True when [transcript] should NOT become a turn: the mic heard
  /// the call's own voice (or nothing at all).
  bool swallows(String transcript) {
    final String heard = _normalize(transcript);
    if (heard.isEmpty) {
      return true;
    }
    if (!_speaking && !_recentlySpoke()) {
      return false;
    }
    final String spoken = _spoken;
    if (spoken.isEmpty) {
      return false;
    }
    // A stray syllable the speaker left behind, nothing more.
    if (heard.length <= 2) {
      return true;
    }
    // Every heard word is part of the spoken reply: a clean fragment
    // of the assistant's own utterance picked up mid-pause.
    if (_wordsAllIn(heard, spoken)) {
      return true;
    }
    // Enough of the heard words match the spoken reply, in order
    // (word-prefix tolerant): a fragment the recognizer heard with
    // split words ("saya buat kan" for "saya buatkan").
    if (_wordCoverage(heard, spoken) >= 0.6) {
      return true;
    }
    // A close garble of the spoken reply as a whole.
    if (_isGarbleOf(heard, spoken)) {
      return true;
    }
    return false;
  }

  bool _recentlySpoke() {
    if (_speaking) {
      return true;
    }
    if (_finishedAt < 0) {
      return false;
    }
    return _now() - _finishedAt <= _tailWindow.inMicroseconds;
  }

  int _now() => _nowMicros?.call() ?? _ownWatch.elapsedMicroseconds;

  /// True when every word of [heard] appears in [spoken].
  bool _wordsAllIn(String heard, String spoken) {
    final List<String> heardWords = _words(heard);
    if (heardWords.isEmpty) {
      return true;
    }
    final Set<String> spokenWords = _words(spoken).toSet();
    return heardWords.every(spokenWords.contains);
  }

  /// Share of [heard] words that match [spoken] words IN ORDER, where
  /// a word matches when it is the spoken word itself (exact — the
  /// cursor moves on) or a SEAM of one ("buat" / "kan" for "buatkan" —
  /// counts WITHOUT consuming the spoken word, because one reply word
  /// the recognizer split can feed SEVERAL heard words: "buat kan"
  /// must both score against the single "buatkan").
  double _wordCoverage(String heard, String spoken) {
    final List<String> heardWords = _words(heard);
    final List<String> spokenWords = _words(spoken);
    if (heardWords.isEmpty || spokenWords.isEmpty) {
      return 0;
    }
    int matched = 0;
    int spokenAt = 0;
    for (final String word in heardWords) {
      for (int i = spokenAt; i < spokenWords.length; i++) {
        if (word == spokenWords[i]) {
          matched++;
          spokenAt = i + 1;
          break;
        }
        if (_isSeamOf(word, spokenWords[i])) {
          matched++;
          break;
        }
      }
    }
    return matched / heardWords.length;
  }

  /// True when [word] is a front or back seam of [target] — the
  /// recognizer heard the word's start (≥4 chars) or its tail (≥3
  /// chars, strictly shorter than the word) alone.
  bool _isSeamOf(String word, String target) {
    if (word.length >= 4 && target.startsWith(word)) {
      return true;
    }
    return word.length >= 3 &&
        word.length < target.length &&
        target.endsWith(word);
  }

  /// True when [heard] is a close garble of the whole spoken reply.
  bool _isGarbleOf(String heard, String spoken) {
    final int longest = heard.length > spoken.length
        ? heard.length
        : spoken.length;
    final int distance = _levenshtein(heard, spoken);
    return (longest - distance) / longest >= 0.72;
  }

  /// Classic DP edit distance, bounded by the input sizes (echo checks
  /// run once per settled transcript — never in a partial path).
  int _levenshtein(String a, String b) {
    final int n = a.length;
    final int m = b.length;
    if (n == 0) {
      return m;
    }
    if (m == 0) {
      return n;
    }
    List<int> previous = List<int>.generate(m + 1, (int j) => j);
    List<int> current = List<int>.filled(m + 1, 0);
    for (int i = 1; i <= n; i++) {
      current[0] = i;
      for (int j = 1; j <= m; j++) {
        final int cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        int best = current[j - 1] + 1;
        if (previous[j] + 1 < best) {
          best = previous[j] + 1;
        }
        if (previous[j - 1] + cost < best) {
          best = previous[j - 1] + cost;
        }
        current[j] = best;
      }
      final List<int> swap = previous;
      previous = current;
      current = swap;
    }
    return previous[m];
  }

  /// Lowercase, punctuation stripped, runs of whitespace collapsed.
  /// Unicode letters and digits survive, so non-Latin scripts (zh, ja,
  /// ko...) normalize into words too.
  static String _normalize(String text) {
    return text
        .toLowerCase()
        .replaceAll(_nonWord, ' ')
        .replaceAll(_spaceRuns, ' ')
        .trim();
  }

  static List<String> _words(String text) =>
      text.isEmpty ? const <String>[] : text.split(' ');

  static final RegExp _nonWord = RegExp('[^\\p{L}\\p{N}]+', unicode: true);
  static final RegExp _spaceRuns = RegExp(' +');
}
