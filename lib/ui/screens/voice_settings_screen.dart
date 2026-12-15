import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../services/voice_languages.dart';
import '../../services/voice_tts_service.dart';
import '../theme.dart';

/// v1.58.0 — the multilingual voice-call settings screen.
///
/// Auto language detection, response language (registry picker with
/// search), the TTS voice, speech rate, live-translation mode and a
/// Test-voice button. Every change persists immediately through
/// [SettingsController] (the same mechanism the main Settings screen
/// rides). The TTS tile probes the installed engine once on open
/// (loading → ready / offline); a dead or missing engine degrades to the
/// offline label and a disabled Test-voice button — never to a platform
/// error.
class VoiceSettingsScreen extends ConsumerStatefulWidget {
  const VoiceSettingsScreen({super.key});

  @override
  ConsumerState<VoiceSettingsScreen> createState() =>
      _VoiceSettingsScreenState();
}

class _VoiceSettingsScreenState extends ConsumerState<VoiceSettingsScreen> {
  /// False until the one-shot engine probe resolves; drives the
  /// loading spinner in the voice tile and the status row.
  bool _probeDone = false;

  /// True when the installed TTS engine answers — the gate for the
  /// Test-voice button and the voice picker's engine rows.
  bool _ttsReady = false;

  /// Registry rows the engine reports languages for (probe result); the
  /// rows the voice sheet offers. Empty for a dead engine.
  List<VoiceLanguage> _engineLanguages = const <VoiceLanguage>[];

  @override
  void initState() {
    super.initState();
    // Fire-and-forget: build renders the loading state, the completion
    // rebuilds through setState below. A dead engine answers (or a
    // missing one throws inside the service and is swallowed there), so
    // this never hangs the screen.
    unawaited(_probeEngine());
  }

  /// The one-shot capability probe: is the engine alive, and which
  /// registry languages does it speak? [VoiceTtsService] guards every
  /// engine call itself; the belt-and-braces catch keeps an overridden
  /// provider honest. The UI stays in the loading state until this lands.
  Future<void> _probeEngine() async {
    final VoiceTtsService tts = ref.read(voiceTtsServiceProvider);
    bool ready = false;
    List<VoiceLanguage> languages = const <VoiceLanguage>[];
    try {
      ready = await tts.isReady();
      if (ready) {
        languages = await tts.availableLanguages();
      }
    } catch (_) {
      // Dead or missing engine — the offline labels carry the news.
    }
    if (!mounted) return;
    setState(() {
      _ttsReady = ready;
      _engineLanguages = languages;
      _probeDone = true;
    });
  }

  /// The settings-write half, narrowed to the v1.58/v1.59/v1.66 voice
  /// fields: the same immediate-persistence pattern as
  /// SettingsScreen._commit.
  void _commit({
    bool? voiceAiProcessing,
    bool? voiceAutoDetect,
    String? voiceResponseLanguage,
    String? voiceTtsVoice,
    double? voiceSpeechRate,
    String? voiceTranslationMode,
    double? voiceSilenceSeconds,
  }) {
    final AppSettings current = ref.read(settingsProvider);
    ref
        .read(settingsProvider.notifier)
        .update(
          current.copyWith(
            voiceAiProcessing: voiceAiProcessing,
            voiceAutoDetect: voiceAutoDetect,
            voiceResponseLanguage: voiceResponseLanguage,
            voiceTtsVoice: voiceTtsVoice,
            voiceSpeechRate: voiceSpeechRate,
            voiceTranslationMode: voiceTranslationMode,
            voiceSilenceSeconds: voiceSilenceSeconds,
          ),
        );
  }

  /// Tile subtitle: the Automatic label, or the picked language's own
  /// name (unknown codes fall back to the Automatic label).
  String _responseLanguageValue(AppStrings strings, AppSettings settings) {
    final VoiceLanguage? row = voiceLanguageByCode(
      settings.voiceResponseLanguage,
    );
    if (settings.voiceResponseLanguage == 'auto' || row == null) {
      return strings.voiceResponseAuto;
    }
    return row.nativeName;
  }

  /// Tile subtitle: the stored engine voice name, or the default-voice
  /// label while the engine picks the voice matching the language.
  String _ttsVoiceValue(AppStrings strings, AppSettings settings) {
    if (settings.voiceTtsVoice.isEmpty) return strings.voiceTtsVoiceDefault;
    return settings.voiceTtsVoice;
  }

  /// Opens the response-language sheet. The popped value ('auto' or a
  /// registry base code) persists as voiceResponseLanguage; dismissing
  /// the sheet leaves settings untouched.
  Future<void> _pickResponseLanguage(BuildContext context) async {
    final AppSettings settings = ref.read(settingsProvider);
    final String? picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => _LanguageSheet(
        strings: stringsOf(context),
        current: settings.voiceResponseLanguage,
      ),
    );
    if (picked == null) return;
    _commit(voiceResponseLanguage: picked);
  }

  /// Opens the TTS voice sheet. Simplification (v1.58.0): the engine API
  /// resolves voices BY LANGUAGE (VoiceTtsService.bestVoiceFor) and
  /// never lists voice names for a sheet, so the sheet offers the
  /// engine's DEFAULT voice per probed language — picking a language row
  /// therefore persists that language as the response language AND keeps
  /// voiceTtsVoice at '' (the engine default speaks it). The 'Default
  /// voice' row only clears a previously stored voice name.
  Future<void> _pickTtsVoice(BuildContext context) async {
    final AppSettings settings = ref.read(settingsProvider);
    final String? picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => _TtsVoiceSheet(
        strings: stringsOf(context),
        languages: _engineLanguages,
        current: settings.voiceResponseLanguage,
      ),
    );
    if (picked == null) return;
    if (picked == 'default') {
      _commit(voiceTtsVoice: '');
      return;
    }
    _commit(voiceTtsVoice: '', voiceResponseLanguage: picked);
  }

  /// Speaks a short sample sentence in the response language (the app
  /// language while 'auto') with the stored voice name and rate — the
  /// service clamps the rate into 0.1..2.0 and no-ops silently on a dead
  /// engine, which the disabled button keeps out of reach anyway.
  Future<void> _testVoice() async {
    final AppSettings settings = ref.read(settingsProvider);
    final String baseCode = settings.voiceResponseLanguage == 'auto'
        ? settings.languageCode
        : settings.voiceResponseLanguage;
    final VoiceTtsService tts = ref.read(voiceTtsServiceProvider);
    unawaited(
      tts.speak(
        _sampleSentence(baseCode),
        baseCode: baseCode,
        voiceName: settings.voiceTtsVoice.isEmpty
            ? null
            : settings.voiceTtsVoice,
        rate: settings.voiceSpeechRate,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.voiceSettingsTitle)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last card above the system navigation bar.
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Recognition ------------------------------------------
            _card(
              child: SwitchListTile(
                key: const Key('voice-autodetect-toggle'),
                contentPadding: EdgeInsets.zero,
                title: Text(strings.voiceAutoDetectLabel),
                subtitle: Text(
                  strings.voiceAutoDetectHint,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
                value: settings.voiceAutoDetect,
                onChanged: (bool value) => _commit(voiceAutoDetect: value),
              ),
            ),
            const SizedBox(height: 16),

            // -- Response language ------------------------------------
            _card(
              child: ListTile(
                key: const Key('voice-response-language-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.translate_rounded),
                title: Text(strings.voiceResponseLanguageLabel),
                subtitle: Text(
                  _responseLanguageValue(strings, settings),
                  key: const Key('voice-response-language-value'),
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickResponseLanguage(context),
              ),
            ),
            const SizedBox(height: 16),

            // -- TTS voice (probed engine) ----------------------------
            _card(
              child: ListTile(
                key: const Key('voice-tts-voice-tile'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.record_voice_over_outlined,
                  color: _ttsReady ? kAccentColor : palette.muted,
                ),
                title: Text(strings.voiceTtsVoiceLabel),
                subtitle: Text(
                  _ttsVoiceValue(strings, settings),
                  key: const Key('voice-tts-voice-value'),
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: _probeDone
                    ? const Icon(Icons.chevron_right_rounded)
                    : const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                onTap: () => _pickTtsVoice(context),
              ),
            ),
            const SizedBox(height: 16),

            // -- Speech rate ------------------------------------------
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    strings.voiceRateLabel,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Slider(
                    key: const Key('voice-rate-slider'),
                    min: 0.1,
                    max: 2.0,
                    // 0.1 grid: a drag lands on exact tenths.
                    divisions: 19,
                    label: settings.voiceSpeechRate.toStringAsFixed(1),
                    // Clamped for display so a foreign, out-of-range
                    // restored value can never crash the slider.
                    value: _normalizeRate(settings.voiceSpeechRate),
                    onChanged: (double value) =>
                        _commit(voiceSpeechRate: _normalizeRate(value)),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Text(
                        strings.voiceRateSlow,
                        style: TextStyle(fontSize: 11, color: palette.muted),
                      ),
                      Text(
                        strings.voiceRateNormal,
                        style: TextStyle(fontSize: 11, color: palette.muted),
                      ),
                      Text(
                        strings.voiceRateFast,
                        style: TextStyle(fontSize: 11, color: palette.muted),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Live translation -------------------------------------
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      strings.voiceTranslationLabel,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  SegmentedButton<String>(
                    key: const Key('voice-translation-mode'),
                    segments: <ButtonSegment<String>>[
                      ButtonSegment<String>(
                        value: 'off',
                        label: Text(strings.voiceTranslationOff),
                      ),
                      ButtonSegment<String>(
                        value: 'once',
                        label: Text(strings.voiceTranslationOnce),
                      ),
                      ButtonSegment<String>(
                        value: 'continuous',
                        label: Text(strings.voiceTranslationContinuous),
                      ),
                    ],
                    selected: <String>{settings.voiceTranslationMode},
                    onSelectionChanged: (Set<String> selection) =>
                        _commit(voiceTranslationMode: selection.first),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Test voice -------------------------------------------
            // Disabled until the probe says the engine answers; the
            // offline note replaces the spinner once it says otherwise.
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  FilledButton.icon(
                    key: const Key('voice-test-voice-btn'),
                    onPressed: _ttsReady ? _testVoice : null,
                    icon: const Icon(Icons.volume_up_rounded, size: 18),
                    label: Text(strings.voiceTestVoiceBtn),
                  ),
                  const SizedBox(height: 12),
                  if (!_probeDone)
                    const Center(
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else if (!_ttsReady)
                    Row(
                      key: const Key('voice-no-tts-engine'),
                      children: <Widget>[
                        Icon(
                          Icons.error_outline,
                          size: 16,
                          color: Theme.of(context).colorScheme.error,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            strings.voiceNoTtsEngine,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Silence threshold (v1.66.0) --------------------------
            // How long the call waits after the last recognized words
            // with no new sound before the collected speech is flushed
            // as ONE settled sentence and processed; the call then
            // keeps listening for the next utterance. Deliberately the
            // SECOND-TO-LAST card (the AI-processing toggle stays last):
            // every v1.58.0 layout expectation above (rate slider
            // on-screen, translation card within the cache extent) is
            // preserved byte-for-byte, and the bottom of the list is
            // where the newest cards live.
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    strings.voiceSilenceLabel,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    strings.voiceSilenceHint,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  Slider(
                    key: const Key('voice-silence-slider'),
                    min: minVoiceSilenceSeconds,
                    max: maxVoiceSilenceSeconds,
                    // 0.5 s grid: a drag lands on exact half seconds.
                    divisions:
                        ((maxVoiceSilenceSeconds - minVoiceSilenceSeconds) * 2)
                            .round(),
                    label: strings.voiceSilenceValue(
                      _normalizeSilence(settings.voiceSilenceSeconds),
                    ),
                    // Clamped for display so a foreign, out-of-range
                    // restored value can never crash the slider.
                    value: _normalizeSilence(settings.voiceSilenceSeconds),
                    onChanged: (double value) =>
                        _commit(voiceSilenceSeconds: _normalizeSilence(value)),
                  ),
                  Text(
                    strings.voiceSilenceValue(
                      _normalizeSilence(settings.voiceSilenceSeconds),
                    ),
                    key: const Key('voice-silence-value'),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: palette.muted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- AI-assisted processing (v1.59.0) ---------------------
            // Deliberately the LAST card: every v1.58.0 layout
            // expectation above (rate slider on-screen, translation card
            // within the cache extent) is preserved byte-for-byte. ON
            // (default): each utterance is refined by the configured AI
            // provider before it lands in the open chat. OFF: the raw
            // on-device recognizer transcript is sent verbatim.
            _card(
              child: SwitchListTile(
                key: const Key('voice-ai-processing-toggle'),
                contentPadding: EdgeInsets.zero,
                title: Text(strings.voiceAiProcessingLabel),
                subtitle: Text(
                  strings.voiceAiProcessingHint,
                  key: const Key('voice-ai-processing-value'),
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
                value: settings.voiceAiProcessing,
                onChanged: (bool value) => _commit(voiceAiProcessing: value),
              ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  /// Snap a raw slider position onto the one-decimal 0.1..2.0 grid —
  /// the value the settings store keeps (the service clamps again on
  /// use, so a foreign value cannot reach the engine out of range).
  double _normalizeRate(double raw) {
    final double clamped = raw < 0.1 ? 0.1 : (raw > 2.0 ? 2.0 : raw);
    return double.parse(clamped.toStringAsFixed(1));
  }

  /// Snap a raw slider position onto the half-second 1.0..10.0 grid —
  /// the silence-threshold value the settings store keeps (the seams
  /// clamp again, so a foreign restored value stays in range).
  double _normalizeSilence(double raw) {
    final double clamped = raw < minVoiceSilenceSeconds
        ? minVoiceSilenceSeconds
        : (raw > maxVoiceSilenceSeconds ? maxVoiceSilenceSeconds : raw);
    return double.parse(clamped.toStringAsFixed(1));
  }

  Widget _card({required Widget child}) => Container(
    decoration: BoxDecoration(
      color: context.zSurface,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: context.zBorder),
    ),
    // Material so ListTiles can paint their ink on a proper ancestor.
    child: Material(
      type: MaterialType.transparency,
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    ),
  );
}

/// Sample sentences for the Test-voice button — a tiny phrasebook over
/// the app languages plus the registry's top languages; any other code
/// falls back to English so the button always says something.
const Map<String, String> _kSampleSentences = <String, String>{
  'en': 'Hello! This is how I will sound.',
  'id': 'Halo! Beginilah nantinya suara saya.',
  'es': '¡Hola! Así sonará mi voz.',
  'ja': 'こんにちは！これが私の声になります。',
  'zh': '你好！这就是我的声音。',
  'de': 'Hallo! So werde ich klingen.',
};

String _sampleSentence(String code) =>
    _kSampleSentences[code] ?? _kSampleSentences['en']!;

/// Response-language bottom sheet: 'Automatic' first, then every
/// registry language (the neutral one-row-per-code view) behind a search
/// field matching native, English and code names. Pops the picked code
/// ('auto' or a registry base code); a barrier dismissal pops nothing.
class _LanguageSheet extends StatefulWidget {
  const _LanguageSheet({required this.strings, required this.current});

  final AppStrings strings;
  final String current;

  @override
  State<_LanguageSheet> createState() => _LanguageSheetState();
}

class _LanguageSheetState extends State<_LanguageSheet> {
  final TextEditingController _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = widget.strings;
    final String query = _search.text.trim().toLowerCase();
    final List<VoiceLanguage> rows = query.isEmpty
        ? kVoiceLanguagesNeutral
        : <VoiceLanguage>[
            for (final VoiceLanguage language in kVoiceLanguagesNeutral)
              if (language.nativeName.toLowerCase().contains(query) ||
                  language.englishName.toLowerCase().contains(query) ||
                  language.code.contains(query))
                language,
          ];
    return Padding(
      key: const Key('voice-language-sheet'),
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.language_rounded, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      strings.voicePickLanguageTitle,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const Key('voice-language-search'),
                controller: _search,
                decoration: InputDecoration(
                  hintText: strings.voiceLanguageSearchHint,
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                ),
                // Any keystroke re-runs the filtered row list below.
                onChanged: (String _) => setState(() {}),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView(
                children: <Widget>[
                  ListTile(
                    key: const Key('voice-language-auto'),
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                    leading: const Icon(Icons.autorenew_rounded),
                    title: Text(strings.voiceResponseAuto),
                    trailing: widget.current == 'auto'
                        ? const Icon(Icons.check_rounded)
                        : null,
                    onTap: () => Navigator.of(context).pop('auto'),
                  ),
                  for (final VoiceLanguage language in rows)
                    ListTile(
                      key: Key('voice-language-${language.code}'),
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                      ),
                      title: Text(language.nativeName),
                      subtitle: Text(
                        language.englishName,
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: widget.current == language.code
                          ? const Icon(Icons.check_rounded)
                          : null,
                      onTap: () => Navigator.of(context).pop(language.code),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// TTS voice bottom sheet — the engine-language defaults of the v1.58.0
/// simplification (see [_VoiceSettingsScreenState._pickTtsVoice]): the
/// 'Default voice' row plus one row per probed engine language, with the
/// current response language checked. Pops 'default' or a registry code;
/// a dead engine shows only the default row and the offline note.
class _TtsVoiceSheet extends StatelessWidget {
  const _TtsVoiceSheet({
    required this.strings,
    required this.languages,
    required this.current,
  });

  final AppStrings strings;
  final List<VoiceLanguage> languages;
  final String current;

  @override
  Widget build(BuildContext context) {
    final ZPalette palette = context.palette;
    return Padding(
      key: const Key('voice-tts-voice-sheet'),
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.record_voice_over_outlined, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      strings.voiceTtsVoiceLabel,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                children: <Widget>[
                  ListTile(
                    key: const Key('voice-voice-default'),
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                    leading: const Icon(Icons.speaker_rounded),
                    title: Text(strings.voiceTtsVoiceDefault),
                    onTap: () => Navigator.of(context).pop('default'),
                  ),
                  for (final VoiceLanguage language in languages)
                    ListTile(
                      key: Key('voice-voice-${language.code}'),
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                      ),
                      title: Text(language.nativeName),
                      subtitle: Text(
                        language.englishName,
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: current == language.code
                          ? const Icon(Icons.check_rounded)
                          : null,
                      onTap: () => Navigator.of(context).pop(language.code),
                    ),
                  if (languages.isEmpty)
                    Padding(
                      key: const Key('voice-tts-voice-empty'),
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        strings.voiceNoTtsEngine,
                        style: TextStyle(fontSize: 12, color: palette.muted),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
