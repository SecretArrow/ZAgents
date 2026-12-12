/// v1.58.0 — the provider-independent MULTILINGUAL language registry.
///
/// The contract every voice-call component codes against: the language
/// table is pure data (no plugin imports — tests and UIs read it freely),
/// while the CAPABILITY half (which languages the installed TTS/STT
/// engines actually answer for) is probed at runtime by the services
/// (voice_tts_service / speech_service) and intersected with this table —
/// a language is only ever ADVERTISED as supported when both sides have
/// been observed to work.
library;

/// The writing system a language uses — the first-pass router for
/// automatic detection (see voice_language_detector.dart).
enum VoiceScript {
  latin,
  cyrillic,
  arabic,
  devanagari,
  han,
  kana,
  hangul,
  thai,
  hebrew,
  greek,
  tamil,
  sinhala,
  gurmukhi,
}

/// One supported-or-candidate language row. [ttsLocale] is the flutter_tts
/// locale id ('id-ID'); [sttLocale] is the speech_to_text id ('id_ID').
/// Regional variants (en-GB vs en-US) are their own rows whose [code]
/// still names the base language, with [region] telling them apart.
class VoiceLanguage {
  const VoiceLanguage({
    required this.code,
    required this.region,
    required this.nativeName,
    required this.englishName,
    required this.ttsLocale,
    required this.sttLocale,
    required this.script,
  });

  /// Base BCP-47 language code ('en', 'id', 'zh', ...).
  final String code;

  /// Region subtag ('US', 'GB', '' for the neutral row).
  final String region;

  /// The language's own name for itself ('Bahasa Indonesia').
  final String nativeName;

  /// English name ('Indonesian') for pickers and fallback labels.
  final String englishName;

  /// flutter_tts language id.
  final String ttsLocale;

  /// speech_to_text locale id.
  final String sttLocale;

  /// Primary script — used by the detector's script router.
  final VoiceScript script;

  /// Picker label: native name + region qualifier when non-neutral.
  String get label =>
      region.isEmpty ? nativeName : '$nativeName (${_regionLabel(region)})';

  static String _regionLabel(String region) => switch (region) {
    'US' => 'US',
    'GB' => 'UK',
    'AU' => 'AUS',
    'BR' => 'Brazil',
    'PT' => 'Portugal',
    'MX' => 'LatAm',
    '419' => 'LatAm',
    'CN' => 'Simplified',
    'TW' => 'Traditional',
    'HK' => 'Hong Kong',
    _ => region,
  };
}

/// The registry: every language the voice system knows a priori, ordered
/// with the languages this app's user base leans on first. Extending the
/// list is the ONLY step needed to teach the app a new language — every
/// consumer iterates this table.
const List<VoiceLanguage> kVoiceLanguages = <VoiceLanguage>[
  // ── primary ───────────────────────────────────────────────────────────
  VoiceLanguage(
    code: 'id',
    region: '',
    nativeName: 'Bahasa Indonesia',
    englishName: 'Indonesian',
    ttsLocale: 'id-ID',
    sttLocale: 'id_ID',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'en',
    region: '',
    nativeName: 'English',
    englishName: 'English',
    ttsLocale: 'en-US',
    sttLocale: 'en_US',
    script: VoiceScript.latin,
  ),
  // ── Asian languages ───────────────────────────────────────────────────
  VoiceLanguage(
    code: 'ms',
    region: '',
    nativeName: 'Bahasa Melayu',
    englishName: 'Malay',
    ttsLocale: 'ms-MY',
    sttLocale: 'ms_MY',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'ja',
    region: '',
    nativeName: '日本語',
    englishName: 'Japanese',
    ttsLocale: 'ja-JP',
    sttLocale: 'ja_JP',
    script: VoiceScript.kana,
  ),
  VoiceLanguage(
    code: 'ko',
    region: '',
    nativeName: '한국어',
    englishName: 'Korean',
    ttsLocale: 'ko-KR',
    sttLocale: 'ko_KR',
    script: VoiceScript.hangul,
  ),
  VoiceLanguage(
    code: 'zh',
    region: 'CN',
    nativeName: '简体中文',
    englishName: 'Mandarin Chinese',
    ttsLocale: 'zh-CN',
    sttLocale: 'zh_CN_#Hans',
    script: VoiceScript.han,
  ),
  VoiceLanguage(
    code: 'zh',
    region: 'TW',
    nativeName: '繁體中文',
    englishName: 'Mandarin Chinese',
    ttsLocale: 'zh-TW',
    sttLocale: 'zh_TW_#Hant',
    script: VoiceScript.han,
  ),
  VoiceLanguage(
    code: 'yue',
    region: 'HK',
    nativeName: '粤语',
    englishName: 'Cantonese',
    ttsLocale: 'zh-HK',
    sttLocale: 'zh_HK_#Hant',
    script: VoiceScript.han,
  ),
  VoiceLanguage(
    code: 'th',
    region: '',
    nativeName: 'ไทย',
    englishName: 'Thai',
    ttsLocale: 'th-TH',
    sttLocale: 'th_TH',
    script: VoiceScript.thai,
  ),
  VoiceLanguage(
    code: 'vi',
    region: '',
    nativeName: 'Tiếng Việt',
    englishName: 'Vietnamese',
    ttsLocale: 'vi-VN',
    sttLocale: 'vi_VN',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'fil',
    region: '',
    nativeName: 'Filipino',
    englishName: 'Filipino',
    ttsLocale: 'fil-PH',
    sttLocale: 'fil_PH',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'hi',
    region: '',
    nativeName: 'हिन्दी',
    englishName: 'Hindi',
    ttsLocale: 'hi-IN',
    sttLocale: 'hi_IN',
    script: VoiceScript.devanagari,
  ),
  VoiceLanguage(
    code: 'bn',
    region: '',
    nativeName: 'বাংলা',
    englishName: 'Bengali',
    ttsLocale: 'bn-IN',
    sttLocale: 'bn_IN',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'ur',
    region: '',
    nativeName: 'اردو',
    englishName: 'Urdu',
    ttsLocale: 'ur-PK',
    sttLocale: 'ur_PK',
    script: VoiceScript.arabic,
  ),
  VoiceLanguage(
    code: 'ar',
    region: '',
    nativeName: 'العربية',
    englishName: 'Arabic',
    ttsLocale: 'ar-SA',
    sttLocale: 'ar_SA',
    script: VoiceScript.arabic,
  ),
  // ── European languages ─────────────────────────────────────────────────
  VoiceLanguage(
    code: 'es',
    region: '',
    nativeName: 'Español',
    englishName: 'Spanish',
    ttsLocale: 'es-ES',
    sttLocale: 'es_ES',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'es',
    region: 'MX',
    nativeName: 'Español',
    englishName: 'Spanish',
    ttsLocale: 'es-MX',
    sttLocale: 'es_MX',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'fr',
    region: '',
    nativeName: 'Français',
    englishName: 'French',
    ttsLocale: 'fr-FR',
    sttLocale: 'fr_FR',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'de',
    region: '',
    nativeName: 'Deutsch',
    englishName: 'German',
    ttsLocale: 'de-DE',
    sttLocale: 'de_DE',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'pt',
    region: 'BR',
    nativeName: 'Português',
    englishName: 'Portuguese',
    ttsLocale: 'pt-BR',
    sttLocale: 'pt_BR',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'pt',
    region: 'PT',
    nativeName: 'Português',
    englishName: 'Portuguese',
    ttsLocale: 'pt-PT',
    sttLocale: 'pt_PT',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'it',
    region: '',
    nativeName: 'Italiano',
    englishName: 'Italian',
    ttsLocale: 'it-IT',
    sttLocale: 'it_IT',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'nl',
    region: '',
    nativeName: 'Nederlands',
    englishName: 'Dutch',
    ttsLocale: 'nl-NL',
    sttLocale: 'nl_NL',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'ru',
    region: '',
    nativeName: 'Русский',
    englishName: 'Russian',
    ttsLocale: 'ru-RU',
    sttLocale: 'ru_RU',
    script: VoiceScript.cyrillic,
  ),
  VoiceLanguage(
    code: 'uk',
    region: '',
    nativeName: 'Українська',
    englishName: 'Ukrainian',
    ttsLocale: 'uk-UA',
    sttLocale: 'uk_UA',
    script: VoiceScript.cyrillic,
  ),
  VoiceLanguage(
    code: 'pl',
    region: '',
    nativeName: 'Polski',
    englishName: 'Polish',
    ttsLocale: 'pl-PL',
    sttLocale: 'pl_PL',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'tr',
    region: '',
    nativeName: 'Türkçe',
    englishName: 'Turkish',
    ttsLocale: 'tr-TR',
    sttLocale: 'tr_TR',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'sv',
    region: '',
    nativeName: 'Svenska',
    englishName: 'Swedish',
    ttsLocale: 'sv-SE',
    sttLocale: 'sv_SE',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'nb',
    region: '',
    nativeName: 'Norsk',
    englishName: 'Norwegian',
    ttsLocale: 'nb-NO',
    sttLocale: 'nb_NO',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'da',
    region: '',
    nativeName: 'Dansk',
    englishName: 'Danish',
    ttsLocale: 'da-DK',
    sttLocale: 'da_DK',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'fi',
    region: '',
    nativeName: 'Suomi',
    englishName: 'Finnish',
    ttsLocale: 'fi-FI',
    sttLocale: 'fi_FI',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'el',
    region: '',
    nativeName: 'Ελληνικά',
    englishName: 'Greek',
    ttsLocale: 'el-GR',
    sttLocale: 'el_GR',
    script: VoiceScript.greek,
  ),
  VoiceLanguage(
    code: 'ro',
    region: '',
    nativeName: 'Română',
    englishName: 'Romanian',
    ttsLocale: 'ro-RO',
    sttLocale: 'ro_RO',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'cs',
    region: '',
    nativeName: 'Čeština',
    englishName: 'Czech',
    ttsLocale: 'cs-CZ',
    sttLocale: 'cs_CZ',
    script: VoiceScript.latin,
  ),
  // ── other languages ──────────────────────────────────────────────────
  VoiceLanguage(
    code: 'he',
    region: '',
    nativeName: 'עברית',
    englishName: 'Hebrew',
    ttsLocale: 'he-IL',
    sttLocale: 'he_IL',
    script: VoiceScript.hebrew,
  ),
  VoiceLanguage(
    code: 'fa',
    region: '',
    nativeName: 'فارسی',
    englishName: 'Persian',
    ttsLocale: 'fa-IR',
    sttLocale: 'fa_IR',
    script: VoiceScript.arabic,
  ),
  VoiceLanguage(
    code: 'sw',
    region: '',
    nativeName: 'Kiswahili',
    englishName: 'Swahili',
    ttsLocale: 'sw-KE',
    sttLocale: 'sw_KE',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'ta',
    region: '',
    nativeName: 'தமிழ்',
    englishName: 'Tamil',
    ttsLocale: 'ta-IN',
    sttLocale: 'ta_IN',
    script: VoiceScript.tamil,
  ),
  VoiceLanguage(
    code: 'te',
    region: '',
    nativeName: 'తెలుగు',
    englishName: 'Telugu',
    ttsLocale: 'te-IN',
    sttLocale: 'te_IN',
    script: VoiceScript.latin,
  ),
  VoiceLanguage(
    code: 'ne',
    region: '',
    nativeName: 'नेपाली',
    englishName: 'Nepali',
    ttsLocale: 'ne-NP',
    sttLocale: 'ne_NP',
    script: VoiceScript.devanagari,
  ),
  VoiceLanguage(
    code: 'pa',
    region: '',
    nativeName: 'ਪੰਜਾਬੀ',
    englishName: 'Punjabi',
    ttsLocale: 'pa-IN',
    sttLocale: 'pa_IN',
    script: VoiceScript.gurmukhi,
  ),
  VoiceLanguage(
    code: 'si',
    region: '',
    nativeName: 'සිංහල',
    englishName: 'Sinhala',
    ttsLocale: 'si-LK',
    sttLocale: 'si_LK',
    script: VoiceScript.sinhala,
  ),
];

/// All base language codes, in registry order, deduplicated.
List<String> get kVoiceLanguageCodes =>
    <String>{for (final VoiceLanguage l in kVoiceLanguages) l.code}
        .toList(growable: false);

/// The FIRST row whose code matches [code] (case-insensitive), or null.
VoiceLanguage? voiceLanguageByCode(String code) {
  final String wanted = code.trim().toLowerCase();
  for (final VoiceLanguage l in kVoiceLanguages) {
    if (l.code == wanted) return l;
  }
  return null;
}

/// The rows of one base [code], neutral row first.
List<VoiceLanguage> voiceLanguagesOfBase(String code) => <VoiceLanguage>[
  for (final VoiceLanguage l in kVoiceLanguages)
    if (l.code == code.trim().toLowerCase()) l,
];

/// Tolerant match of an ENGINE-reported locale ('id-ID', 'id_ID',
/// 'zh_CN_#Hans', plain 'id') to a registry row: an exact tts/stt locale
/// hit wins first — the pass that routes 'zh-HK' to the Cantonese row,
/// because the yue row's locale prefix names another base code and is
/// invisible to a base-code-only scan — then the bare base code resolves
/// to that language's first row; null when nothing matches. The voice
/// services use this to intersect engine capability with the registry.
VoiceLanguage? voiceLanguageByEngineLocale(String locale) {
  final String cleaned = locale.trim().toLowerCase().replaceAll('_', '-');
  for (final VoiceLanguage l in kVoiceLanguages) {
    if (l.ttsLocale.toLowerCase() == cleaned ||
        l.sttLocale.toLowerCase().replaceAll('_', '-') == cleaned) {
      return l;
    }
  }
  return voiceLanguageByCode(cleaned.split('-').first);
}

/// v1.58.0 — the intersection consumers actually display: every registry
/// row whose base code is present in [engineCodes] — engine-reported
/// language ids, already tolerated through voiceLanguageByEngineLocale
/// by the caller. Order follows the registry so pickers stay stable, and
/// codes without a registry row are simply ignored.
List<VoiceLanguage> voiceLanguagesSupportedBy(Set<String> engineCodes) {
  final Set<String> wanted = <String>{
    for (final String raw in engineCodes) raw.trim().toLowerCase(),
  };
  return <VoiceLanguage>[
    for (final VoiceLanguage l in kVoiceLanguages)
      if (wanted.contains(l.code)) l,
  ];
}

/// v1.58.0 — neutral-row view of the registry — one row per base code,
/// the first row of each code winning (so 'zh' is represented by the
/// Simplified-Chinese row and 'pt' by the Brazil row) — for the
/// response-language picker.
List<VoiceLanguage> get kVoiceLanguagesNeutral {
  final Set<String> seen = <String>{};
  final List<VoiceLanguage> rows = <VoiceLanguage>[];
  for (final VoiceLanguage l in kVoiceLanguages) {
    if (seen.add(l.code)) rows.add(l);
  }
  return rows;
}

/// v1.58.0 — true when the registry has a row whose base code is [code]
/// (case-insensitive, whitespace tolerated) — the cheap membership check
/// callers run before probing the installed engines.
bool isKnownVoiceLanguage(String code) => voiceLanguageByCode(code) != null;
