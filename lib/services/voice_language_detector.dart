/// v1.58.0 — PURE Dart transcript-based language identification.
///
/// The STT engines behind the voice call hand back no language id, so
/// the language of a call rides on the transcript itself: every FINAL
/// turn is probed with [detectVoiceLanguage], and
/// [VoiceLanguageConsensus] folds those per-turn guesses into one
/// sticky session language. Nothing here does I/O or imports a plugin;
/// the detector is a pure mapping from transcript to guess and never
/// throws, whatever the STT wrote.
///
/// Single-shot algorithm ([detectVoiceLanguage]):
/// 1. SCRIPT ROUTING — a character-class census counts the letters of
///    the transcript per Unicode block (kana, hangul, han, thai,
///    devanagari, arabic, hebrew, greek, cyrillic, tamil, sinhala,
///    gurmukhi, latin). When the non-Latin letters own at least 0.7 of
///    all letters, the dominant non-Latin script routes the guess at
///    confidence 0.95: kana -> ja; han -> zh UNLESS kana is also
///    present (then ja); hangul -> ko; thai -> th; devanagari -> hi;
///    arabic -> ar, or ur when the Urdu-only letters (U+06BE / U+06C1
///    / U+06D2) appear; hebrew -> he; greek -> el; cyrillic -> ru, or
///    uk when i-grave (U+0456), yi (U+0457) or ye (U+0454) appears
///    without yo (U+0451) or yery (U+044B); tamil -> ta; sinhala ->
///    si; gurmukhi -> pa. Below that share the text is Latin-dominant
///    and falls through to Latin scoring.
/// 2. LATIN SCORING — tokenize on whitespace, lowercase, trim the
///    punctuation off token edges. Every candidate language scores
///    stopwordHits / wordCount + 0.4 * ngramHits / wordCount against
///    its const stopword table (multi-word phrases such as
///    `por favor` count as hits too) and its per-language accent set.
///    The top score wins; confidence is min(0.9, 0.35 + 0.5 * score),
///    and a top-two tie within 0.02 means the pick is genuinely
///    ambiguous and carries confidence 0.4. Fewer than three words,
///    or zero hits in EVERY language (a technical utterance like
///    `git push origin main`), degrades to null — the caller keeps
///    listening or keeps the session language.
/// 3. MIXED TURNS — stopwords are counted across languages within one
///    transcript, so the dominant side of a code-switch wins:
///    `Tolong create folder baru di project ini` is id.
/// 4. DEGENERATE INPUT — empty, whitespace-only or punctuation-only
///    transcripts carry no letters and return null.
library;

/// One single-shot detection result.
///
/// [code] is a base BCP-47 language code ('id', 'ja', ...) naming the
/// same base languages as the rows of voice_languages.dart;
/// [confidence] is the 0..1 certainty — 0.95 for a script-routed
/// guess, up to 0.9 for a Latin-scored one, 0.4 when the top two
/// Latin scores tie.
class VoiceLanguageGuess {
  const VoiceLanguageGuess({required this.code, required this.confidence});

  /// Base BCP-47 language code of the guess ('id', 'ja', ...).
  final String code;

  /// Certainty of the guess, 0..1.
  final double confidence;
}

/// Single-shot detection of one transcript — the FINAL STT result of
/// one turn. Null when the transcript carries too little evidence:
/// empty, fewer than three Latin words, or no stopwords in any
/// language (a pure technical utterance). The caller then keeps
/// listening or keeps the session language instead of switching.
VoiceLanguageGuess? detectVoiceLanguage(String transcript) {
  final Map<String, int> counts = _letterCensus(transcript);
  int totalLetters = 0;
  for (final int n in counts.values) {
    totalLetters += n;
  }
  if (totalLetters == 0) return null;
  final int nonLatin = totalLetters - (counts['latin'] ?? 0);
  if (nonLatin / totalLetters >= 0.7) {
    final String? routed = _routeDominantScript(counts, transcript);
    if (routed != null) {
      return VoiceLanguageGuess(code: routed, confidence: 0.95);
    }
  }
  return _scoreLatin(transcript);
}

/// Census order: the first script with the top count wins a tie —
/// kana deliberately precedes han so 日本語テキスト routes to ja.
const List<String> _kScriptOrder = <String>[
  'kana',
  'hangul',
  'han',
  'thai',
  'devanagari',
  'arabic',
  'hebrew',
  'greek',
  'cyrillic',
  'tamil',
  'sinhala',
  'gurmukhi',
];

/// Urdu-only letters of the Arabic block: 06BE, 06C1, 06D2.
const List<int> _kUrduLetters = <int>[0x06BE, 0x06C1, 0x06D2];

/// Letters Russian never uses: і (0456), ї (0457), є (0454).
const List<int> _kUkrainianLetters = <int>[0x0456, 0x0457, 0x0454];

/// Letters Ukrainian never uses: ё (0451), ы (044B).
const List<int> _kRussianLetters = <int>[0x0451, 0x044B];

/// Latin-script candidates with their stopword tables — real, common
/// function words per language, single words and multi-word phrases
/// alike. Map order is the deterministic tie-breaker when languages
/// score exactly the same: da is declared before nb on purpose, so
/// identical Danish and Norwegian scores resolve to da.
const Map<String, Set<String>> _kLatinStopwords = <String, Set<String>>{
  'id': <String>{
    'yang',
    'di',
    'ke',
    'dari',
    'tidak',
    'apa',
    'dengan',
    'ini',
    'itu',
    'saya',
    'kamu',
    'bisa',
    'sudah',
    'belum',
    'ada',
    'tolong',
    'buatkan',
    'adalah',
    'atau',
    'kalau',
    'untuk',
    'banget',
    'nih',
  },
  'en': <String>{
    'the',
    'a',
    'is',
    'are',
    'you',
    'can',
    'please',
    'this',
    'that',
    'what',
    'do',
    'and',
    'with',
    'my',
    'have',
    'will',
    'for',
    'me',
    'of',
    'to',
    'in',
    'it',
    'on',
  },
  'ms': <String>{
    'saya',
    'tak',
    'apa',
    'yang',
    'ini',
    'itu',
    'boleh',
    'dengan',
    'untuk',
    'sangat',
    'ke',
    'di',
    'dari',
    'ada',
    'kerana',
    'macam',
    'awak',
    'lah',
    'buat',
    'dia',
  },
  'es': <String>{
    'el',
    'la',
    'que',
    'no',
    'de',
    'es',
    'por',
    'para',
    'una',
    'con',
    'puedes',
    'por favor',
    'los',
    'las',
    'un',
    'del',
    'al',
    'como',
    'más',
    'pero',
    'está',
  },
  'fr': <String>{
    'le',
    'la',
    'les',
    'je',
    'tu',
    'est',
    'de',
    'des',
    'pour',
    'une',
    'avec',
    'peux',
    's\'il vous plaît',
    'peux-tu',
    'un',
    'du',
    'au',
    'et',
    'pas',
    'vous',
    'vos',
    'mais',
  },
  'de': <String>{
    'der',
    'die',
    'das',
    'ist',
    'und',
    'nicht',
    'ich',
    'du',
    'kann',
    'bitte',
    'mit',
    'für',
    'ein',
    'eine',
    'einen',
  },
  'pt': <String>{
    'o',
    'a',
    'de',
    'não',
    'que',
    'para',
    'com',
    'uma',
    'você',
    'pode',
    'por favor',
    'do',
    'da',
    'em',
    'um',
    'está',
    'muito',
    'mais',
  },
  'it': <String>{
    'il',
    'la',
    'che',
    'non',
    'di',
    'per',
    'con',
    'una',
    'puoi',
    'per favore',
    'un',
    'lo',
    'le',
    'gli',
    'sono',
    'e',
  },
  'nl': <String>{
    'de',
    'het',
    'niet',
    'een',
    'dat',
    'kan',
    'voor',
    'met',
    'graag',
    'alsjeblieft',
    'ik',
    'je',
    'is',
    'en',
    'van',
  },
  'tr': <String>{
    'bir',
    'değil',
    'bu',
    've',
    'için',
    'ben',
    'yap',
    'lütfen',
    'olabilir',
    'mi',
    'çok',
    'ama',
    'var',
    'gibi',
    'nasıl',
  },
  'vi': <String>{
    'không',
    'của',
    'là',
    'và',
    'được',
    'một',
    'những',
    'để',
    'tôi',
    'bạn',
    'cho',
    'này',
    'với',
  },
  'fil': <String>{
    'ang',
    'ng',
    'sa',
    'hindi',
    'ako',
    'ay',
    'para',
    'maaari',
    'isang',
    'gusto',
    'niya',
    'siya',
    'ba',
    'nang',
    'may',
  },
  'sw': <String>{
    'na',
    'ya',
    'kwa',
    'ni',
    'hii',
    'sasa',
    'tafadhali',
    'unaweza',
    'hapa',
    'sana',
    'kama',
    'wewe',
    'mimi',
  },
  'sv': <String>{
    'och',
    'att',
    'inte',
    'en',
    'det',
    'kan',
    'för',
    'med',
    'tack',
    'snälla',
    'jag',
    'du',
    'är',
    'ett',
  },
  'da': <String>{
    'og',
    'ikke',
    'det',
    'kan',
    'for',
    'med',
    'tak',
    'venligst',
    'jeg',
    'du',
    'en',
    'er',
    'mig',
  },
  'nb': <String>{
    'og',
    'ikke',
    'det',
    'kan',
    'for',
    'med',
    'tak',
    'vennligst',
    'jeg',
    'du',
    'en',
    'er',
    'meg',
  },
  'fi': <String>{
    'ja',
    'ei',
    'on',
    'sen',
    'voi',
    'että',
    'kiitos',
    'yksi',
    'minä',
    'sinä',
    'en',
    'et',
    'niin',
    'myös',
  },
  'pl': <String>{
    'nie',
    'jest',
    'to',
    'na',
    'dla',
    'czy',
    'mogę',
    'proszę',
    'dziękuję',
    'ale',
    'jak',
    'co',
    'ja',
    'ty',
    'ma',
    'możesz',
  },
  'ro': <String>{
    'nu',
    'este',
    'un',
    'o',
    'pentru',
    'cu',
    'poți',
    'vă rog',
    'mulțumesc',
    'și',
    'la',
    'dar',
    'pot',
    'să',
    'te',
    'mai',
  },
  'cs': <String>{
    'ne',
    'je',
    'to',
    'na',
    'pro',
    'můžete',
    'prosím',
    'děkuji',
    'ale',
    'jak',
    'co',
    'já',
    'ty',
    'se',
    'že',
    'jsem',
  },
};

/// Accent / diacritic tiebreakers per Latin-script language: a word
/// carrying one of these characters counts one ngram hit for that
/// language. The sets intentionally overlap (ç is fr, pt and tr
/// alike) — the stopword table stays the discriminator; the accents
/// only nudge the score.
const Map<String, Set<String>> _kAccentChars = <String, Set<String>>{
  'fr': <String>{'à', 'è', 'é', 'ê', 'ç', 'ù', 'â', 'î', 'ô'},
  'es': <String>{'ñ', '¿', '¡', 'á', 'í', 'ó', 'ú'},
  'pt': <String>{'ã', 'õ', 'ç', 'â', 'ê', 'á', 'é', 'í', 'ó', 'ú'},
  'de': <String>{'ö', 'ü', 'ß', 'ä'},
  'da': <String>{'å', 'ø', 'æ'},
  'nb': <String>{'å', 'ø', 'æ'},
  'sv': <String>{'å', 'ä', 'ö'},
  'fi': <String>{'ä', 'ö'},
  'ro': <String>{'ă', 'ș', 'ț', 'â', 'î'},
  'tr': <String>{'ı', 'ğ', 'ş', 'ç', 'ö', 'ü'},
  'vi': <String>{
    'đ',
    'ư',
    'ơ',
    'ô',
    'ạ',
    'ả',
    'ấ',
    'ầ',
    'ẩ',
    'ẫ',
    'ậ',
    'ắ',
    'ằ',
    'ẳ',
    'ẵ',
    'ặ',
    'ẹ',
    'ẻ',
    'ẽ',
    'ế',
    'ề',
    'ể',
    'ễ',
    'ệ',
    'ỉ',
    'ị',
    'ọ',
    'ỏ',
    'ố',
    'ồ',
    'ổ',
    'ỗ',
    'ộ',
    'ớ',
    'ờ',
    'ở',
    'ỡ',
    'ợ',
    'ụ',
    'ủ',
    'ứ',
    'ừ',
    'ử',
    'ữ',
    'ự',
    'ỳ',
    'ỵ',
    'ỷ',
    'ỹ',
  },
  'pl': <String>{'ł', 'ą', 'ę', 'ż', 'ź', 'ć', 'ś', 'ń', 'ó'},
  'cs': <String>{'č', 'ř', 'š', 'ž', 'ý', 'á', 'í', 'é', 'ě', 'ů', 'ň'},
};

/// Rolling consensus with hysteresis — the call's session language.
///
/// The session language changes only after [stableTurns] consecutive
/// turns agree on the SAME new code, and a single foreign turn — or a
/// single foreign word inside otherwise-steady text — never flips it.
///
/// Semantics, precisely:
/// - [observe] runs the single-shot detector on one FINAL transcript
///   and returns the guess the caller should act on after the turn:
///   the settled session language when one exists, otherwise the
///   pending turn's own guess (so a caller may pre-warm engines),
///   null when nothing is known at all.
/// - [current] is null until [stableTurns] consecutive turns agree
///   on one code — the FIRST acquisition needs the same evidence as
///   any later flip.
/// - Once a language is current, a DIFFERENT code only arms a
///   candidate streak. The streak must reach [stableTurns] without an
///   intervening turn in the current language (which forgets it) to
///   flip the session; one agreeing foreign turn is never enough.
/// - Null observations (too short, technical, empty) do not reset a
///   candidate streak; three or more CONSECUTIVE nulls clear the
///   pending candidate but keep the current language and confidence.
/// - [reset] clears everything — language, candidate and streaks.
class VoiceLanguageConsensus {
  /// How many consecutive agreeing turns settle or flip the language.
  VoiceLanguageConsensus({this.stableTurns = 2})
    : assert(stableTurns >= 1, 'stableTurns must be positive');

  /// Turns of agreement required to settle or flip the session.
  final int stableTurns;

  String? _current;
  double _currentConfidence = 0;
  String? _candidate;
  int _candidateStreak = 0;
  int _nullStreak = 0;

  /// The session language, or null before enough evidence.
  String? current() => _current;

  /// Feeds one FINAL transcript and returns the ACTIVE guess after
  /// the turn — the settled session language when one exists, else
  /// the pending detection, else null.
  VoiceLanguageGuess? observe(String transcript) {
    final VoiceLanguageGuess? guess = detectVoiceLanguage(transcript);
    if (guess == null) {
      _nullStreak++;
      if (_nullStreak >= 3) {
        _candidate = null;
        _candidateStreak = 0;
      }
    } else {
      _nullStreak = 0;
      if (guess.code == _current) {
        _candidate = null;
        _candidateStreak = 0;
        _currentConfidence = guess.confidence;
      } else if (guess.code == _candidate) {
        _candidateStreak++;
        if (_candidateStreak >= stableTurns) {
          _current = guess.code;
          _currentConfidence = guess.confidence;
          _candidate = null;
          _candidateStreak = 0;
        }
      } else {
        _candidate = guess.code;
        _candidateStreak = 1;
      }
    }
    final String? settled = _current;
    if (settled != null) {
      return VoiceLanguageGuess(code: settled, confidence: _currentConfidence);
    }
    return guess;
  }

  /// Clears language, candidate and streaks — the next call starts
  /// from null again.
  void reset() {
    _current = null;
    _currentConfidence = 0;
    _candidate = null;
    _candidateStreak = 0;
    _nullStreak = 0;
  }
}

/// Census of every letter of [text] per script class — 'other'
/// characters (whitespace, digits, punctuation, emoji) are not
/// letters and do not vote.
Map<String, int> _letterCensus(String text) {
  final Map<String, int> counts = <String, int>{};
  for (final int cu in text.codeUnits) {
    final String cls = _scriptClassOf(cu);
    if (cls == 'other') continue;
    counts[cls] = (counts[cls] ?? 0) + 1;
  }
  return counts;
}

/// Unicode-block class of one code unit: one of the twelve routed
/// script names, 'latin', or 'other'.
String _scriptClassOf(int cu) {
  if (cu == 0xD7 || cu == 0xF7) return 'other'; // × and ÷ are symbols
  if ((cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A)) {
    return 'latin';
  }
  if (cu >= 0xC0 && cu <= 0x24F) return 'latin';
  if (cu >= 0x1E00 && cu <= 0x1EFF) return 'latin';
  if (cu >= 0x3040 && cu <= 0x30FF) return 'kana';
  if (cu >= 0xAC00 && cu <= 0xD7AF) return 'hangul';
  if (cu >= 0x1100 && cu <= 0x11FF) return 'hangul';
  if (cu >= 0x4E00 && cu <= 0x9FFF) return 'han';
  if (cu >= 0x0E00 && cu <= 0x0E7F) return 'thai';
  if (cu >= 0x0900 && cu <= 0x097F) return 'devanagari';
  if (cu >= 0x0600 && cu <= 0x06FF) return 'arabic';
  if (cu >= 0x0590 && cu <= 0x05FF) return 'hebrew';
  if (cu >= 0x0370 && cu <= 0x03FF) return 'greek';
  if (cu >= 0x0400 && cu <= 0x04FF) return 'cyrillic';
  if (cu >= 0x0B80 && cu <= 0x0BFF) return 'tamil';
  if (cu >= 0x0D80 && cu <= 0x0DFF) return 'sinhala';
  if (cu >= 0x0A00 && cu <= 0x0A7F) return 'gurmukhi';
  return 'other';
}

/// Routes by the dominant non-Latin script of the census, with the
/// han-with-kana, Urdu and Ukrainian disambiguations applied.
String? _routeDominantScript(Map<String, int> counts, String text) {
  String dominant = '';
  int best = 0;
  for (final String script in _kScriptOrder) {
    final int n = counts[script] ?? 0;
    if (n > best) {
      best = n;
      dominant = script;
    }
  }
  if (best == 0) return null;
  return switch (dominant) {
    'kana' => 'ja',
    'han' => (counts['kana'] ?? 0) > 0 ? 'ja' : 'zh',
    'hangul' => 'ko',
    'thai' => 'th',
    'devanagari' => 'hi',
    'arabic' => _hasAnyCodeUnit(text, _kUrduLetters) ? 'ur' : 'ar',
    'hebrew' => 'he',
    'greek' => 'el',
    'cyrillic' => _looksUkrainian(text) ? 'uk' : 'ru',
    'tamil' => 'ta',
    'sinhala' => 'si',
    'gurmukhi' => 'pa',
    _ => null,
  };
}

/// True when the Ukrainian-only letters appear without the
/// Russian-only ones — Cyrillic text then reads as Ukrainian.
bool _looksUkrainian(String text) =>
    _hasAnyCodeUnit(text, _kUkrainianLetters) &&
    !_hasAnyCodeUnit(text, _kRussianLetters);

/// True when [text] carries any code unit of [wanted].
bool _hasAnyCodeUnit(String text, List<int> wanted) {
  for (final int cu in text.codeUnits) {
    if (wanted.contains(cu)) return true;
  }
  return false;
}

/// Latin-script scoring of the whole transcript: stopwords and accent
/// ngrams of every candidate table, dominant score wins.
VoiceLanguageGuess? _scoreLatin(String transcript) {
  final List<String> raw = transcript
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((String t) => t.isNotEmpty)
      .toList(growable: false);
  final List<String> tokens = <String>[];
  for (final String t in raw) {
    final String cleaned = _trimNonLetters(t);
    if (cleaned.isNotEmpty) tokens.add(cleaned);
  }
  final int wordCount = tokens.length;
  if (wordCount < 3) return null;
  String bestLang = '';
  double bestScore = 0.0;
  double runnerUpScore = 0.0;
  for (final MapEntry<String, Set<String>> entry in _kLatinStopwords.entries) {
    final String lang = entry.key;
    final Set<String> stopwords = entry.value;
    int hits = 0;
    for (final String token in tokens) {
      if (stopwords.contains(token)) hits++;
    }
    for (final String phrase in stopwords) {
      if (phrase.contains(' ')) hits += _phraseHits(phrase, tokens);
    }
    final Set<String> accents = _kAccentChars[lang] ?? const <String>{};
    int ngramHits = 0;
    for (final String token in raw) {
      for (final String accent in accents) {
        if (token.contains(accent)) {
          ngramHits++;
          break;
        }
      }
    }
    final double score = (hits + 0.4 * ngramHits) / wordCount;
    if (score > bestScore) {
      runnerUpScore = bestScore;
      bestScore = score;
      bestLang = lang;
    } else if (score > runnerUpScore) {
      runnerUpScore = score;
    }
  }
  if (bestScore <= 0) return null; // No hits anywhere: no guess.
  final double confidence;
  if (bestScore - runnerUpScore <= 0.02) {
    confidence = 0.4; // Top two indistinguishable: low-confidence pick
  } else {
    final double full = 0.35 + 0.5 * bestScore;
    confidence = full > 0.9 ? 0.9 : full;
  }
  return VoiceLanguageGuess(code: bestLang, confidence: confidence);
}

/// Counts the occurrences of the multi-word stopword [phrase] as a
/// consecutive run of [tokens].
int _phraseHits(String phrase, List<String> tokens) {
  final List<String> parts = phrase.split(' ');
  int hits = 0;
  for (int i = 0; i + parts.length <= tokens.length; i++) {
    bool matched = true;
    for (int j = 0; j < parts.length; j++) {
      if (tokens[i + j] != parts[j]) {
        matched = false;
        break;
      }
    }
    if (matched) hits++;
  }
  return hits;
}

/// Trims the non-letter characters off both edges of [token] —
/// `¿puedes` scores as `puedes`, `carpeta?` as `carpeta`.
String _trimNonLetters(String token) {
  int start = 0;
  int end = token.length;
  while (start < end && _scriptClassOf(token.codeUnitAt(start)) == 'other') {
    start++;
  }
  while (end > start && _scriptClassOf(token.codeUnitAt(end - 1)) == 'other') {
    end--;
  }
  return token.substring(start, end);
}
