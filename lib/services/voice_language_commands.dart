/// v1.58.0 — the voice-call LANGUAGE COMMAND parser: PURE mapping of
/// one final transcript to an explicit language intent.
///
/// The voice call controller runs EVERY final transcript through
/// [parseVoiceLanguageCommand] BEFORE treating it as a task instruction:
/// an explicit request to change the assistant's response language
/// routes to a language change, and everything else flows on as the
/// ordinary instruction it is. Nothing here does I/O, holds state or
/// throws — a transcript that is not a language command resolves to type
/// [VoiceLanguageCommandType.none], never to a crash and never to a
/// wrong switch.
///
/// Detection is a priority ladder of anchored patterns over a
/// normalized (lowercased, whitespace-collapsed, edge punctuation
/// stripped) copy of the transcript; the FIRST family whose pattern
/// consumes the whole utterance wins:
/// 1. languageSwitchAnswer — 'answer in Japanese', 'reply/respond in
///    `<lang>`', 'responde en español', 'jawab dalam bahasa Inggris',
///    '`<X>`で答えて'.
/// 2. languageSwitch — 'speak/talk/use `<lang>`', 'please speak
///    `<lang>`', 'gunakan/pakai bahasa `<X>`', 'jawab bahasa `<X>`',
///    'parle/parlez `<lang>`', 'habla `<lang>`', '`<X>`で話してください',
///    '`<X>`でお願いします', '请说`<lang>`', '用`<lang>`回答'.
/// 3. translationMode — 'translate everything/what I say into/to
///    `<lang>`', 'terjemahkan semua yang saya bilang ke bahasa `<X>`',
///    '常に`<lang>`に翻訳して'; plus the turn-OFF forms 'stop translating'
///    / 'berhenti menerjemahkan', which carry a null code.
/// 4. translateOnce — 'translate this/that into/to `<lang>`',
///    'terjemahkan ini/itu ke bahasa `<X>`', 'これを`<lang>`に翻訳して'.
/// 5. autoMode — 'automatic language', 'match my language', 'bahasa
///    otomatis', 'jawab otomatis', '自動で' — always a null code.
/// 6. none — the fall-through for every ordinary instruction.
///
/// Deliberate negatives: the `<lang>` slot must match a name in
/// [kVoiceLanguageNameToCode] EXACTLY, so 'speak Martian' and 'can you
/// speak louder english words' resolve to none; question-formed
/// utterances ('what languages do you speak', 'do you speak french')
/// are demoted to none by the question-opener guard before the ladder
/// runs; a bare 'translate' has no object and no language, so it is
/// none; and a bare '話してください' names no target language either —
/// every family above needs the language slot filled to fire.
library;

/// What one final transcript resolved to.
class VoiceLanguageCommand {
  const VoiceLanguageCommand({required this.type, this.code, this.raw = ''});

  /// The resolved intent family (see [VoiceLanguageCommandType]).
  final VoiceLanguageCommandType type;

  /// Target BASE language code ('en', 'id', ...) for languageSwitch,
  /// languageSwitchAnswer, translationMode and translateOnce. Null for
  /// autoMode, for a translation turn-OFF, and for type none.
  final String? code;

  /// The transcript, verbatim — the caller echoes it into its record.
  final String raw;
}

/// The intent families a transcript can resolve to.
enum VoiceLanguageCommandType {
  /// 'speak English' / 'gunakan bahasa Indonesia' — switch RESPONSE
  /// language.
  languageSwitch,

  /// 'answer in Japanese' — same effect as languageSwitch, phrased as
  /// an answer-mode request.
  languageSwitchAnswer,

  /// 'translate what I say into English' — translation MODE toggle: a
  /// set code turns continuous translation on, a null code ('stop
  /// translating') turns it off.
  translationMode,

  /// 'translate this into Indonesian' — one-shot translation of THIS
  /// utterance.
  translateOnce,

  /// 'automatic language' / 'jawab otomatis' — back to auto matching.
  autoMode,

  /// Not a language command — an ordinary instruction.
  none,
}

/// Language name -> base code: the resolution table every pattern family
/// captures its `<lang>` slot against. English names and native names
/// both live here, all lowercase, so 'english', 'bahasa inggris' and
/// '英語' all reach 'en'. Values are BASE codes pinned to
/// kVoiceLanguageCodes by the unit test, so this table can never drift
/// from the registry. '英文' is the Mandarin word for English demanded
/// by the '请说`<lang>`' family.
const Map<String, String> kVoiceLanguageNameToCode = <String, String>{
  // English names.
  'english': 'en',
  'indonesian': 'id',
  'japanese': 'ja',
  'mandarin': 'zh',
  'chinese': 'zh',
  'cantonese': 'yue',
  'korean': 'ko',
  'thai': 'th',
  'vietnamese': 'vi',
  'filipino': 'fil',
  'malay': 'ms',
  'hindi': 'hi',
  'bengali': 'bn',
  'urdu': 'ur',
  'arabic': 'ar',
  'spanish': 'es',
  'french': 'fr',
  'german': 'de',
  'portuguese': 'pt',
  'italian': 'it',
  'dutch': 'nl',
  'russian': 'ru',
  'ukrainian': 'uk',
  'polish': 'pl',
  'turkish': 'tr',
  'swedish': 'sv',
  'norwegian': 'nb',
  'danish': 'da',
  'finnish': 'fi',
  'greek': 'el',
  'romanian': 'ro',
  'czech': 'cs',
  'hebrew': 'he',
  'persian': 'fa',
  'swahili': 'sw',
  'tamil': 'ta',
  'telugu': 'te',
  'nepali': 'ne',
  'punjabi': 'pa',
  'sinhala': 'si',
  // Indonesian names for the neighborhood languages.
  'bahasa indonesia': 'id',
  'bahasa inggris': 'en',
  'bahasa jepang': 'ja',
  'bahasa korea': 'ko',
  'bahasa mandarin': 'zh',
  'bahasa arab': 'ar',
  'bahasa spanyol': 'es',
  'bahasa prancis': 'fr',
  'bahasa jerman': 'de',
  'bahasa rusia': 'ru',
  // Native and CJK names.
  '日本語': 'ja',
  '英語': 'en',
  '英文': 'en',
  '中国語': 'zh',
  '中文': 'zh',
  '粤语': 'yue',
  '한국어': 'ko',
  'ไทย': 'th',
  'tiếng việt': 'vi',
  'हिन्दी': 'hi',
  'العربية': 'ar',
  'español': 'es',
  'français': 'fr',
  'deutsch': 'de',
  'português': 'pt',
  'italiano': 'it',
  'nederlands': 'nl',
  'русский': 'ru',
  'українська': 'uk',
  'polski': 'pl',
  'türkçe': 'tr',
  'svenska': 'sv',
  'norsk': 'nb',
  'dansk': 'da',
  'suomi': 'fi',
  'ελληνικά': 'el',
  'română': 'ro',
  'čeština': 'cs',
  'עברית': 'he',
  'فارسی': 'fa',
  'kiswahili': 'sw',
  'தமிழ்': 'ta',
  'తెలుగు': 'te',
  'नेपाली': 'ne',
  'ਪੰਜਾਬੀ': 'pa',
  'සිංහල': 'si',
};

// ── normalization ────────────────────────────────────────────────────────

/// Edge punctuation tolerated on either side of the utterance — ASCII
/// and the CJK end marks a transcript routinely carries.
const String _edgePunctuation = '.,!?;:·…~\'"`“”„«»()[]{}<>-–—_、。，！？；：～';

/// Lowercase, trim, collapse whitespace runs to single spaces, then
/// strip edge punctuation. The CJK families carry no spaces, so this
/// leaves them byte-identical apart from a trailing '。'.
String _normalize(String transcript) {
  String t = transcript.toLowerCase().trim();
  t = t.replaceAll(RegExp(r'\s+'), ' ');
  t = _stripEdgePunctuation(t);
  return t.trim();
}

String _stripEdgePunctuation(String s) {
  int start = 0;
  int end = s.length;
  while (start < end && _edgePunctuation.contains(s[start])) {
    start++;
  }
  while (end > start && _edgePunctuation.contains(s[end - 1])) {
    end--;
  }
  return s.substring(start, end);
}

// ── question guard ────────────────────────────────────────────────────────

/// Question openers that demote a speak/translate utterance to none:
/// 'what languages do you speak' asks ABOUT languages, it does not
/// order one. The opener must be the first word(s) of the sentence.
const List<String> _questionOpeners = <String>[
  'what',
  'which',
  'how many',
  'do you',
  'can you say',
];

/// The verbs that make a question opener language-relevant.
const List<String> _speechVerbs = <String>[
  'speak',
  'talk',
  'say',
  'translate',
  'answer',
  'reply',
  'respond',
];

bool _isQuestionAboutLanguages(String t) {
  bool opensWithQuestion = false;
  for (final String opener in _questionOpeners) {
    if (t == opener || t.startsWith('$opener ')) {
      opensWithQuestion = true;
      break;
    }
  }
  if (!opensWithQuestion) {
    return false;
  }
  for (final String verb in _speechVerbs) {
    if (t.contains(verb)) {
      return true;
    }
  }
  return false;
}

// ── pattern fragments ────────────────────────────────────────────────────

/// Politeness prefixes tolerated before an English verb — stackable, so
/// 'please', 'can you', 'could you' and 'would you' all still let the
/// command through ('can you speak english' IS a switch; 'do you speak
/// english' is a question and was already demoted above).
const String _polite =
    r'(?:please\s+|kindly\s+|can\s+you\s+|could\s+you\s+|'
    r'would\s+you\s+)*';

/// Trailing politeness tolerated after the language name.
const String _tail = r'(?:\s+(?:please|thanks|saja))?';

/// The name alternation: every map key, longest first, so longer names
/// win over their own prefixes inside the regex alternation.
final String _nameAlt = _buildNameAlternation();

String _buildNameAlternation() {
  final List<String> names = kVoiceLanguageNameToCode.keys.toList();
  names.sort((String a, String b) => b.length.compareTo(a.length));
  return names.join('|');
}

/// One rung of the priority ladder: the compiled pattern, the family it
/// resolves to, and whether the language name sits in capture group 1
/// (fixed-code families like autoMode capture nothing).
class _VoiceRule {
  _VoiceRule(String source, this.type, this.capturesLanguage)
    : regExp = RegExp(source);

  final RegExp regExp;
  final VoiceLanguageCommandType type;
  final bool capturesLanguage;
}

// ── the priority ladder ───────────────────────────────────────────────────
// List order IS priority: languageSwitchAnswer first, then
// languageSwitch, translationMode, translateOnce, autoMode.

final List<_VoiceRule> _rules = <_VoiceRule>[
  // languageSwitchAnswer — 'answer in Japanese' and friends.
  _VoiceRule(
    '^(?:$_polite)(?:answer|reply|respond)\\s+in\\s+($_nameAlt)$_tail\$',
    VoiceLanguageCommandType.languageSwitchAnswer,
    true,
  ),
  _VoiceRule(
    '^(?:por\\s+favor\\s+)?responde\\s+en\\s+($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitchAnswer,
    true,
  ),
  _VoiceRule(
    '^jawab\\s+dalam\\s+(?:bahasa\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitchAnswer,
    true,
  ),
  _VoiceRule(
    '^($_nameAlt)で答えて(?:ください)?\$',
    VoiceLanguageCommandType.languageSwitchAnswer,
    true,
  ),
  // languageSwitch — 'speak English' and friends.
  _VoiceRule(
    '^(?:$_polite)(?:speak|talk|use)\\s+(?:in\\s+)?($_nameAlt)$_tail\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^(?:$_polite)(?:gunakan|pakai)\\s+(?:bahasa\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^jawab\\s+(?:bahasa\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^($_nameAlt)で話してください\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^($_nameAlt)でお願いします\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^[请請][说說]($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^用($_nameAlt)回答\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^(?:parle|parlez)\\s+($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  _VoiceRule(
    '^habla\\s+(?:en\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.languageSwitch,
    true,
  ),
  // translationMode — the toggle, including the turn-OFF forms (code
  // null) matched as prefixes so 'stop translating everything' turns it
  // off too.
  _VoiceRule(
    '^stop\\s+translating',
    VoiceLanguageCommandType.translationMode,
    false,
  ),
  _VoiceRule(
    '^berhenti\\s+menerjemah',
    VoiceLanguageCommandType.translationMode,
    false,
  ),
  _VoiceRule(
    '^(?:$_polite)translate\\s+(?:everything|what|whatever)\\s+'
    'i\\s+say\\s+(?:into|to)\\s+($_nameAlt)\$',
    VoiceLanguageCommandType.translationMode,
    true,
  ),
  _VoiceRule(
    '^terjemahkan\\s+semua\\s+yang\\s+saya\\s+'
    '(?:bilang|katakan|ucapkan)\\s+ke\\s+(?:bahasa\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.translationMode,
    true,
  ),
  _VoiceRule(
    '^常に($_nameAlt)に翻訳して(?:ください)?\$',
    VoiceLanguageCommandType.translationMode,
    true,
  ),
  // translateOnce — one-shot translation of THIS utterance.
  _VoiceRule(
    '^(?:$_polite)translate\\s+(?:this|that|it)\\s+(?:into|to)\\s+'
    '($_nameAlt)$_tail\$',
    VoiceLanguageCommandType.translateOnce,
    true,
  ),
  _VoiceRule(
    '^terjemahkan\\s+(?:ini|itu)\\s+ke\\s+(?:bahasa\\s+)?($_nameAlt)\$',
    VoiceLanguageCommandType.translateOnce,
    true,
  ),
  _VoiceRule(
    '^これを($_nameAlt)に翻訳して(?:ください)?\$',
    VoiceLanguageCommandType.translateOnce,
    true,
  ),
  // autoMode — back to automatic matching; never a code.
  _VoiceRule(
    '^automatic\\s+language(?:\\s+mode)?\$',
    VoiceLanguageCommandType.autoMode,
    false,
  ),
  _VoiceRule(
    '^(?:$_polite)match\\s+my\\s+language\$',
    VoiceLanguageCommandType.autoMode,
    false,
  ),
  _VoiceRule('^bahasa\\s+otomatis\$', VoiceLanguageCommandType.autoMode, false),
  _VoiceRule('^jawab\\s+otomatis\$', VoiceLanguageCommandType.autoMode, false),
  _VoiceRule('^自動で', VoiceLanguageCommandType.autoMode, false),
];

// ── the parser ────────────────────────────────────────────────────────────

/// Parses one final [transcript] into a [VoiceLanguageCommand].
///
/// The transcript is normalized, guarded against question forms, then
/// run down the priority ladder; the first rule whose pattern consumes
/// the whole utterance decides the result. A matched-but-unknown
/// language name cannot happen (the alternation only holds known
/// names), yet the lookup still degrades to none rather than to a
/// wrong switch. Never throws, never does I/O.
VoiceLanguageCommand parseVoiceLanguageCommand(String transcript) {
  final String raw = transcript;
  final String t = _normalize(transcript);
  if (t.isEmpty) {
    return const VoiceLanguageCommand(
      type: VoiceLanguageCommandType.none,
      raw: '',
    );
  }
  if (_isQuestionAboutLanguages(t)) {
    return VoiceLanguageCommand(type: VoiceLanguageCommandType.none, raw: raw);
  }
  for (final _VoiceRule rule in _rules) {
    final RegExpMatch? match = rule.regExp.firstMatch(t);
    if (match == null) {
      continue;
    }
    String? code;
    if (rule.capturesLanguage) {
      code = kVoiceLanguageNameToCode[match.group(1)];
      if (code == null) {
        return VoiceLanguageCommand(
          type: VoiceLanguageCommandType.none,
          raw: raw,
        );
      }
    }
    return VoiceLanguageCommand(type: rule.type, code: code, raw: raw);
  }
  return VoiceLanguageCommand(type: VoiceLanguageCommandType.none, raw: raw);
}
