/// v1.59.0 — pure builders for the chat-anchored voice-call directives.
library;

/// The voice call is now ANCHORED IN THE OPEN CHAT: every settled
/// utterance is sent through the normal chat pipeline (so the text is
/// written into that chat) and the reply is spoken aloud. This library
/// composes the two string artifacts that ride along:
///
/// - [voiceReplyDirective] — the block appended to the chat's system
///   prompt while a voice turn runs: reply-language rules, the
///   mid-call language-switch notice, translation mode and the
///   spoken-style clause (the TTS reads what the model writes).
/// - [voiceTranscriptRefinePrompt] — the system prompt of the
///   AI-assisted processing call ([AppSettings.voiceAiProcessing]): the
///   configured provider cleans the raw on-device recognizer transcript
///   before it lands in the chat.
///
/// Everything here is a pure string builder: no I/O, no state, no
/// throws — byte-for-byte identical output for equal arguments, and
/// unknown language codes degrade to English so a block never names a
/// raw code back at the model.

import 'voice_languages.dart';

/// The row every unknown code degrades to: English, the internal
/// language the protocols and tools are written in.
const VoiceLanguage _kFallbackLanguage = VoiceLanguage(
  code: 'en',
  region: '',
  nativeName: 'English',
  englishName: 'English',
  ttsLocale: 'en-US',
  sttLocale: 'en_US',
  script: VoiceScript.latin,
);

/// Registry lookup with the graceful degradation every builder here
/// shares: an unknown or blank code answers the English row instead.
VoiceLanguage _languageOf(String code) =>
    voiceLanguageByCode(code) ?? _kFallbackLanguage;

/// `englishName (nativeName)`, collapsing the redundant English
/// row to just 'English'.
String _namedLabel(VoiceLanguage language) =>
    language.nativeName == language.englishName
    ? language.englishName
    : '${language.englishName} (${language.nativeName})';

/// Code-switching tolerance — the user may mix languages mid-sentence.
const String _kCodeSwitchClause =
    'Code-switching: the user may mix '
    'languages mid-sentence. Understand\n'
    'mixed-language utterances without complaint; never demand one '
    'language.';

/// Identifier preservation — technical identifiers stay verbatim.
const String _kIdentifierClause =
    'Identifiers: never translate or '
    'alter technical identifiers — file names,\n'
    'paths, package names, APIs, commands, code and error text stay\n'
    'verbatim, exactly as given, whatever the reply language.';

/// Spoken-conversation style — the TTS reads what the model writes, so
/// the chat reply itself must stay speakable.
const String _kVoiceStyleClause =
    'Voice style: this is a spoken '
    'conversation. Be concise and natural in\n'
    'phrasing; no markdown lists or headers; short paragraphs; the TTS\n'
    'reads exactly what you write — spell paths and symbols the way '
    'they\n'
    'are said aloud (\'dot slash lib\'), never as markup.';

/// The system-prompt block appended to the OPEN CHAT's system prompt
/// while a voice-call turn runs through the chat pipeline.
///
/// * [responseLanguage] — the PINNED reply language (a spoken command
///   or the settings pin); null = AUTO, the reply follows the language
///   of the user's current turn (named via [userLanguage] when known).
/// * [translationTarget] — the live-translation target while
///   translation mode is on; null = none.
/// * [languageChanged] — true on the first turn after the detected
///   user language flipped, so the model is told to switch too.
///
/// Always returns a non-empty block: even in plain AUTO mode the voice
/// style clause must ride along, because the reply will be spoken.
String voiceReplyDirective({
  required String userLanguage,
  String? responseLanguage,
  String? translationTarget,
  bool languageChanged = false,
}) {
  final VoiceLanguage user = _languageOf(userLanguage);
  final VoiceLanguage? pinned = responseLanguage == null
      ? null
      : _languageOf(responseLanguage);
  return <String>[
    'VOICE CALL REPLY RULES — v1.59.0',
    pinned == null ? _autoReplyClause(user) : _pinnedReplyClause(user, pinned),
    if (languageChanged) voiceLanguageSwitchNotice(user.code),
    _kCodeSwitchClause,
    _kIdentifierClause,
    _kVoiceStyleClause,
    if (translationTarget != null)
      _translationClause(_languageOf(translationTarget)),
  ].join('\n\n');
}

/// The short reminder appended when the user language CHANGES mid-call:
/// names [newCode]'s language and tells the model to switch replies.
String voiceLanguageSwitchNotice(String newCode) {
  final VoiceLanguage now = _languageOf(newCode);
  return 'Language switch: the user now speaks ${_namedLabel(now)}.\n'
      'Switch your replies accordingly.';
}

/// The system prompt of the AI-assisted processing call
/// ([AppSettings.voiceAiProcessing]): the configured provider receives
/// the raw on-device transcript of ONE utterance and answers with the
/// corrected utterance ONLY.
///
/// [userLanguage] is the best-known language of the utterance (detected
/// base code, or the initial mic locale guess); unknown codes degrade
/// to the English row inside the prompt, so the instruction itself
/// always names a real language.
String voiceTranscriptRefinePrompt({String? userLanguage}) {
  final VoiceLanguage language = _languageOf(userLanguage ?? 'en');
  return <String>[
    'You are the speech post-processor of a voice call. You receive the '
        'raw transcript of ONE spoken utterance as heard by an on-device '
        'speech recognizer, most likely in ${_namedLabel(language)}.',
    'Clean it up: remove filler words (um, uh, ehm, ano), fix '
        'capitalization, punctuation and spacing, and repair obvious '
        'mis-hearings (homophone slips, broken word splits, wrong '
        'recognizer-language artifacts).',
    'Never translate the utterance, never answer it, never explain, '
        'never add quotation marks or commentary of any kind. If the '
        'transcript is already clean, return it unchanged.',
    'Reply with the corrected utterance text ONLY — nothing else is '
        'readable by the caller.',
  ].join('\n\n');
}

/// AUTO reply rule: follow the language of each user turn.
String _autoReplyClause(VoiceLanguage user) =>
    'Reply language: the user speaks ${_namedLabel(user)}. Reply in '
    'the\n'
    'language of the user\'s current turn; switch when they switch.';

/// PINNED reply rule: [pinned] on every turn, whatever the turn uses.
String _pinnedReplyClause(VoiceLanguage user, VoiceLanguage pinned) =>
    'Reply language: the user speaks ${_namedLabel(user)}, but reply '
    'in\n'
    '${_namedLabel(pinned)} on every turn, whatever language the '
    'user\'s\n'
    'turn itself uses.';

/// Continuous-translation rule: the reply, a separator, a full
/// translation in [target].
String _translationClause(VoiceLanguage target) =>
    'Translation: after your reply, also append a full '
    '${_namedLabel(target)}\n'
    'translation of that reply, clearly separated — the reply first, '
    'then\n'
    'a line with only \'---\', then the translation.';
