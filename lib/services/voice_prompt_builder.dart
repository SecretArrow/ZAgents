/// v1.58.0 — pure builders for the multilingual voice-call directives.
library;

///
/// The voice system speaks the user's language while every machine it
/// drives keeps speaking its own: this library composes the compact
/// language-directive blocks the voice controllers PREPEND to prompts,
/// so the model converses in the user's language without ever touching
/// the technical fabric — file names, commands, protocol markers —
/// that the run depends on.
///
/// Two consumers:
/// - VOICE CHAT turns (non-execution): the controller prepends
///   [voiceChatPromptBlock] to the chat or system prompt.
/// - OpenCode EXECUTION turns: the voice bridge replaces the runner's
///   bare 'protocol header + objective' composition with
///   [voiceExecutionObjective] — the language block first, then the
///   v1.57 protocol header ([openCodeTaskProtocolHeader]), then the
///   objective — so the executing agent works autonomously in English
///   internally while explaining itself in the user's language.
///
/// Everything here is a pure string builder: no I/O, no state, no
/// throws — byte-for-byte identical output for equal arguments, and
/// unknown language codes degrade to English so a block never names a
/// raw code back at the model.

import 'opencode_approval.dart';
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

/// Code-switching tolerance — shared by the chat and execution blocks.
const String _kCodeSwitchClause =
    'Code-switching: the user may mix '
    'languages mid-sentence. Understand\n'
    'mixed-language utterances without complaint; never demand one '
    'language.';

/// Identifier preservation — shared by the chat and execution blocks.
const String _kIdentifierClause =
    'Identifiers: never translate or '
    'alter technical identifiers — file names,\n'
    'paths, package names, APIs, commands, code and error text stay\n'
    'verbatim, exactly as given, whatever the reply language.';

/// Spoken-conversation style — shared by the chat and execution
/// blocks: the TTS reads what the model writes, so no markup.
const String _kVoiceStyleClause =
    'Voice style: this is a spoken '
    'conversation. Be concise and natural in\n'
    'phrasing; no markdown lists or headers; short paragraphs; the TTS\n'
    'reads exactly what you write — spell paths and symbols the way '
    'they\n'
    'are said aloud (\'dot slash lib\'), never as markup.';

/// One language directive set for a call: what the user speaks, the
/// language the assistant answers in, and whether a continuous
/// translation rides along with every reply.
///
/// Codes are BASE BCP-47 codes ('id', not 'id-ID') resolved against
/// [kVoiceLanguages]; unknown or blank codes degrade to English.
class VoicePromptSpec {
  const VoicePromptSpec({
    required this.userLanguage,
    this.responseLanguage,
    this.translationTarget,
    this.internalLanguage = 'en',
  });

  /// Base code the USER speaks ('id').
  final String userLanguage;

  /// Pinned response-language code, or null for AUTO mode — the reply
  /// matches the language of each user turn.
  final String? responseLanguage;

  /// Continuous-translation target code, or null for none — every
  /// reply gains a clearly separated translation in this language.
  final String? translationTarget;

  /// The language OpenCode instructions are built in — English by
  /// default, kept for reliability; the builders here hard-code it.
  final String internalLanguage;
}

/// The system-prompt block for VOICE CHAT turns (non-execution): the
/// reply-language rule (AUTO turn-matching or the pinned language),
/// the code-switching tolerance, the identifier preservation, the
/// spoken style, and — when [VoicePromptSpec.translationTarget] is
/// set — the continuous-translation rule.
String voiceChatPromptBlock(VoicePromptSpec spec) {
  final VoiceLanguage user = _languageOf(spec.userLanguage);
  final String? pinned = spec.responseLanguage;
  final String? target = spec.translationTarget;
  return <String>[
    'VOICE LANGUAGE RULES — v1.58.0',
    pinned == null
        ? _autoReplyClause(user)
        : _pinnedReplyClause(user, _languageOf(pinned)),
    _kCodeSwitchClause,
    _kIdentifierClause,
    _kVoiceStyleClause,
    if (target != null) _translationClause(_languageOf(target)),
  ].join('\n\n');
}

/// The block the OpenCode EXECUTION path prepends: everything the chat
/// block teaches plus the execution split — converse with the user in
/// [userLanguage] while internal instructions, code, commit messages
/// and all VM-facing text stay English, and the ZAGENTS markers stay
/// verbatim and English so the v1.57 detectors keep working.
String voiceExecutionPromptBlock({required String userLanguage}) {
  final VoiceLanguage user = _languageOf(userLanguage);
  return <String>[
    'VOICE EXECUTION LANGUAGE RULES — v1.58.0',
    'Languages: converse with the user in ${_namedLabel(user)};\n'
        'internal instructions, code, commit messages and all VM-facing '
        'text\n'
        'stay in English.',
    _kCodeSwitchClause,
    _kIdentifierClause,
    _kVoiceStyleClause,
    'Markers: report the run\'s result in ${user.englishName}, ending '
        'the\n'
        'run with the ZAGENTS markers exactly as the v1.57 protocol '
        'spells\n'
        'them — the markers themselves stay in English, never '
        'translated.',
  ].join('\n\n');
}

/// The short reminder appended when the user language CHANGES mid-call:
/// names [newCode]'s language and tells the model to switch replies.
String voiceLanguageSwitchNotice(String newCode) {
  final VoiceLanguage now = _languageOf(newCode);
  return 'Language switch: the user now speaks ${_namedLabel(now)}.\n'
      'Switch your replies accordingly.';
}

/// Turn-1 objective wrapper for the voice execution bridge: the
/// execution language block, a blank line, the v1.57 protocol header
/// ([openCodeTaskProtocolHeader] — the same bytes the task runner
/// composes today), another blank line, then the objective verbatim.
String voiceExecutionObjective({
  required String userLanguage,
  required String objective,
}) {
  final String block = voiceExecutionPromptBlock(userLanguage: userLanguage);
  return '$block\n\n${openCodeTaskProtocolHeader()}\n\n$objective';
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
