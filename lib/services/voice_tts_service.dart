import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';

import 'voice_languages.dart';

/// v1.58.0 — multilingual text-to-speech on `flutter_tts`.
///
/// The speaking half of the voice-call loop. Given a registry base code
/// ('id', 'zh', ...) the service resolves the registry row
/// (voice_languages.dart), picks the engine's best voice for that language
/// and drives the engine: setLanguage(row.ttsLocale) → setVoice(when one
/// resolved) → setSpeechRate(clamped) → speak, the utterance awaited
/// because [isReady] armed awaitSpeakCompletion.
///
/// EVERY engine call is guarded, so a dead or missing engine NEVER throws
/// out of this service: [isReady] answers false, [availableLanguages]
/// returns empty, [bestVoiceFor] null, [speak] and [stop] silently no-op —
/// and nothing is logged. The caller surfaces the limitation through
/// [supportsLanguage] / [availableLanguages] before speaking. The engine is
/// injectable for tests; null constructs the real `FlutterTts()`.
class VoiceTtsService {
  VoiceTtsService({FlutterTts? engine}) : _engine = engine ?? FlutterTts();

  final FlutterTts _engine;

  /// Registry base codes the engine answered for, cached after the first
  /// availability probe. A FAILED probe caches the empty set too, so a
  /// dead engine is not re-asked on every [supportsLanguage].
  Set<String>? _engineCodes;

  /// True when the engine answers. `flutter_tts` exposes no initialize(),
  /// so the probe is awaitSpeakCompletion(true) — the call that also makes
  /// [speak] awaitable — answered non-null/non-false by a live engine; a
  /// null/false answer or a channel error (no plugin installed at all)
  /// means not ready.
  Future<bool> isReady() async {
    try {
      final dynamic ack = await _engine.awaitSpeakCompletion(true);
      return ack != null && ack != false;
    } catch (_) {
      return false;
    }
  }

  /// Every registry row the engine reports a language for, in REGISTRY
  /// order — engine ids are tolerated through voiceLanguageByEngineLocale
  /// (their case and separators vary per platform) and ids without a
  /// registry row are ignored. Empty for a dead engine. The first probe
  /// also primes the [supportsLanguage] cache.
  Future<List<VoiceLanguage>> availableLanguages() async {
    try {
      final dynamic raw = await _engine.getLanguages;
      if (raw is! List) {
        _engineCodes = const <String>{};
        return const <VoiceLanguage>[];
      }
      final Set<String> codes = <String>{};
      for (final dynamic entry in raw) {
        final VoiceLanguage? row = voiceLanguageByEngineLocale(
          entry.toString(),
        );
        if (row != null) codes.add(row.code);
      }
      _engineCodes = codes;
      return voiceLanguagesSupportedBy(codes);
    } catch (_) {
      _engineCodes = const <String>{};
      return const <VoiceLanguage>[];
    }
  }

  /// Registry row present AND the engine reported the language — the cheap
  /// gate the call controller runs before [speak]. The engine answer is
  /// cached after the first availability probe; when nothing has been
  /// probed yet this call performs that one probe itself.
  Future<bool> supportsLanguage(String baseCode) async {
    final String code = baseCode.trim().toLowerCase();
    if (!isKnownVoiceLanguage(code)) return false;
    if (_engineCodes == null) await availableLanguages();
    return _engineCodes!.contains(code);
  }

  /// The engine voice [speak] would use for [baseCode], or null when the
  /// language has no registry row or the engine lists no voice for it —
  /// null means "let the engine default speak". Candidates are getVoices
  /// entries whose normalized locale base equals the code ('zh-HK' and
  /// 'zh_CN_#Hans' both count for 'zh'); [preferredVoice] wins when its
  /// name matches a candidate, otherwise the regional preference does
  /// (zh: CN over TW over HK; pt: BR over PT), ties keeping engine order.
  /// v1.71.0 — speak() path resolver WITH the per-(base, voice) cache:
  /// getVoices is a platform round trip the old code paid before EVERY
  /// speak (per-reply latency). bestVoiceFor (the settings picker) stays
  /// on the UNCACHED [_resolveVoice] so it always reflects the engine's
  /// live voice list.
  Future<Map<String, String>?> _resolveVoiceCached(
    String baseCode,
    String? preferredVoice,
  ) async {
    final String code = baseCode.trim().toLowerCase();
    final String cacheKey = '$code|${preferredVoice ?? ''}';
    if (_voiceCache.containsKey(cacheKey)) {
      return _voiceCache[cacheKey];
    }
    final Map<String, String>? resolved = await _resolveVoice(
      code,
      preferredVoice,
    );
    _voiceCache[cacheKey] = resolved;
    return resolved;
  }

  Future<String?> bestVoiceFor(
    String baseCode, {
    String? preferredVoice,
  }) async {
    final Map<String, String>? voice = await _resolveVoice(
      baseCode,
      preferredVoice,
    );
    return voice?['name'];
  }

  /// Speaks [text] as [baseCode]'s registry row: setLanguage with the
  /// row's ttsLocale, setVoice with the resolved voice (skipped when none
  /// resolved — the engine default then applies), the clamped [rate],
  /// then the utterance, awaited thanks to [isReady]. A not-ready engine,
  /// an unknown base code or a refused engine call degrade to a SILENT
  /// no-op — speak never throws; the controller gates on
  /// [supportsLanguage] and surfaces limitations itself.
  Future<void> speak(
    String text, {
    required String baseCode,
    String? voiceName,
    double rate = 0.5,
  }) async {
    if (!await isReady()) return;
    final List<VoiceLanguage> rows = voiceLanguagesOfBase(baseCode);
    if (rows.isEmpty) return;
    final Map<String, String>? voice = await _resolveVoiceCached(
      baseCode,
      voiceName,
    );
    try {
      await _engine.setLanguage(rows.first.ttsLocale);
      if (voice != null) await _engine.setVoice(voice);
      await setRate(rate);
      await _engine.speak(text);
    } catch (_) {
      // Engine refused the utterance — degrade silently.
    }
  }

  /// Interrupts the current utterance (barge-in). Guarded like every
  /// engine call, so this also completes harmlessly on a dead engine or
  /// when nothing is speaking.
  Future<void> stop() async {
    try {
      await _engine.stop();
    } catch (_) {
      // Nothing to interrupt on a dead engine.
    }
  }

  /// Speech rate for subsequent utterances, clamped into 0.1..2.0 BEFORE
  /// the engine call — out-of-range values error on some platforms.
  Future<void> setRate(double rate) async {
    final double clamped = rate < 0.1 ? 0.1 : (rate > 2.0 ? 2.0 : rate);
    try {
      await _engine.setSpeechRate(clamped);
    } catch (_) {
      // Engine not listening — degrade silently.
    }
  }

  /// Stops any running utterance and drops the availability caches.
  /// `flutter_tts` exposes no dispose API of its own — the engine object
  /// is simply left to the GC after this.
  Future<void> dispose() async {
    _engineCodes = null;
    _voiceCache.clear();
    await stop();
  }

  /// The full getVoices map (name + locale) for [baseCode] — what
  /// [bestVoiceFor] reports the name of and [speak] hands to setVoice —
  /// or null when the base has no registry row or no candidate voice.
  /// v1.71.0 — CACHED per (base, preferred-voice): getVoices is a
  /// platform-channel round trip the old code ran before EVERY speak
  /// (a per-reply latency line); the cache drops with [dispose] (same
  /// lifecycle as the language-availability cache).
  final Map<String, Map<String, String>?> _voiceCache =
      <String, Map<String, String>?>{};

  Future<Map<String, String>?> _resolveVoice(
    String baseCode,
    String? preferredVoice,
  ) async {
    final String code = baseCode.trim().toLowerCase();
    if (voiceLanguagesOfBase(code).isEmpty) return null;
    try {
      final dynamic raw = await _engine.getVoices;
      if (raw is! List) return null;
      final List<Map<String, String>> matches = <Map<String, String>>[];
      for (final dynamic entry in raw) {
        if (entry is! Map) continue;
        final String? name = entry['name']?.toString();
        final String? locale = entry['locale']?.toString();
        if (name == null || locale == null) continue;
        if (_localeBase(locale) != code) continue;
        matches.add(<String, String>{'name': name, 'locale': locale});
      }
      if (matches.isEmpty) return null;
      if (preferredVoice != null) {
        for (final Map<String, String> voice in matches) {
          if (voice['name'] == preferredVoice) return voice;
        }
      }
      Map<String, String> best = matches.first;
      int bestRank = _regionRank(code, best['locale']!);
      for (final Map<String, String> voice in matches.skip(1)) {
        final int rank = _regionRank(code, voice['locale']!);
        if (rank < bestRank) {
          best = voice;
          bestRank = rank;
        }
      }
      return best;
    } catch (_) {
      return null;
    }
  }

  /// Base language of an engine locale id — 'zh_CN_#Hans' → 'zh'.
  String _localeBase(String locale) =>
      locale.trim().toLowerCase().replaceAll('_', '-').split('-').first;

  /// Regional voice preference within one base code: Mandarin prefers
  /// zh-CN over zh-TW over zh-HK, Portuguese pt-BR over pt-PT; anything
  /// unlisted ranks last, ties keeping the engine's own order.
  int _regionRank(String code, String locale) {
    final List<String> parts = locale.trim().replaceAll('_', '-').split('-');
    final String region = parts.length > 1 ? parts[1].toUpperCase() : '';
    return switch (code) {
      'zh' => switch (region) {
        'CN' => 0,
        'TW' => 1,
        'HK' => 2,
        _ => 3,
      },
      'pt' => switch (region) {
        'BR' => 0,
        'PT' => 1,
        _ => 2,
      },
      _ => 0,
    };
  }
}

/// v1.58.0 — the app-wide TTS service. Declared in this file (not di.dart)
/// so the voice-call stack owns its own wiring; override for tests.
final voiceTtsServiceProvider = Provider<VoiceTtsService>((ref) {
  final VoiceTtsService service = VoiceTtsService();
  ref.onDispose(service.dispose);
  return service;
});
