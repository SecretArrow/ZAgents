import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_strings.dart';
import '../../services/voice_call_controller.dart';
import '../../services/voice_languages.dart' show voiceLanguageByCode;
import '../theme.dart';

/// v1.59.0 — the chat-anchored voice call panel: a compact inline card
/// that mounts INSIDE the open chat page (never a pushed route), right
/// above the composer. It renders [voiceCallControllerProvider] — phase
/// caption, language chip, the live transcript line and any error —
/// while the CONVERSATION ITSELF stays in the chat transcript: every
/// utterance is sent through the chat and every reply is a normal chat
/// message that TTS also reads aloud.
///
/// The panel renders NOTHING once the call has ended cleanly ([
/// VoiceCallPhase.ended] is also the initial provider state), so the chat
/// page is byte-identical before and after a call. A call that DIED
/// (mic permission denied) keeps its note on screen until the button
/// dismisses it. The end button ends the call; the home-shell app-bar
/// entry toggles it back on.
class VoiceCallPanel extends ConsumerWidget {
  const VoiceCallPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final VoiceCallState call = ref.watch(voiceCallControllerProvider);
    final bool deadWithNote =
        call.phase == VoiceCallPhase.ended && call.error != null;
    if (call.phase == VoiceCallPhase.ended && !deadWithNote) {
      return const SizedBox.shrink();
    }
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final TextTheme text = Theme.of(context).textTheme;
    final String? chip = _chipLabel(strings, call);
    return Container(
      key: const Key('voice-call-panel'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        children: <Widget>[
          if (call.phase == VoiceCallPhase.connecting)
            const SizedBox(
              key: Key('voice-connecting-spinner'),
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Icon(
              _phaseIcon(call.phase),
              size: 22,
              color: deadWithNote
                  ? Theme.of(context).colorScheme.error
                  : palette.muted,
            ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              _phaseLabel(strings, call.phase),
              key: const Key('voice-phase-label'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          if (chip != null) ...<Widget>[
            const SizedBox(width: 8),
            Flexible(
              child: Container(
                key: const Key('voice-language-chip'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: palette.background,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: palette.border),
                ),
                child: Text(
                  chip,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: palette.muted),
                ),
              ),
            ),
          ],
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // v1.71.0 — the live duration + queue badge row: the
                // user can see the call is alive and how many utterances
                // are waiting while the agent works.
                if (call.phase != VoiceCallPhase.ended &&
                    (call.startedAt != null || call.queuedTurns > 0))
                  Row(
                    children: <Widget>[
                      if (call.startedAt != null)
                        _CallDurationText(
                          key: const Key('voice-call-duration'),
                          startedAt: call.startedAt!,
                        ),
                      if (call.startedAt != null && call.queuedTurns > 0)
                        const SizedBox(width: 8),
                      if (call.queuedTurns > 0)
                        Text(
                          strings.voiceQueuedCount(call.queuedTurns),
                          key: const Key('voice-call-queued'),
                          style: text.bodySmall?.copyWith(
                            color: palette.muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                    ],
                  ),
                if (call.lastTranscript != null)
                  Text(
                    call.lastTranscript!,
                    key: const Key('voice-transcript'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodyMedium?.copyWith(color: palette.muted),
                  ),
                if (call.error != null)
                  Text(
                    call.error!,
                    key: const Key('voice-error'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Semantics(
            button: true,
            label: deadWithNote ? strings.cancel : strings.voiceEntryEndCall,
            child: IconButton.filled(
              key: const Key('voice-call-end'),
              iconSize: 22,
              visualDensity: VisualDensity.compact,
              onPressed: () => deadWithNote
                  ? ref.read(voiceCallControllerProvider.notifier).dismiss()
                  : ref.read(voiceCallControllerProvider.notifier).end(),
              icon: Icon(
                call.phase == VoiceCallPhase.ended
                    ? Icons.mic_off_rounded
                    : Icons.call_end_rounded,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _phaseLabel(AppStrings strings, VoiceCallPhase phase) {
    return switch (phase) {
      VoiceCallPhase.connecting => strings.voiceCallConnecting,
      VoiceCallPhase.listening => strings.voiceCallListening,
      VoiceCallPhase.thinking => strings.voiceCallThinking,
      VoiceCallPhase.speaking => strings.voiceCallSpeaking,
      VoiceCallPhase.ended => strings.voiceCallEnded,
    };
  }

  IconData _phaseIcon(VoiceCallPhase phase) {
    return switch (phase) {
      VoiceCallPhase.connecting => Icons.settings_input_antenna_rounded,
      VoiceCallPhase.listening => Icons.mic_rounded,
      VoiceCallPhase.thinking => Icons.psychology_rounded,
      VoiceCallPhase.speaking => Icons.volume_up_rounded,
      VoiceCallPhase.ended => Icons.mic_off_rounded,
    };
  }

  /// 'Speaking in `<lang>`' while a command pinned the response
  /// language, otherwise 'Detected language: `<lang>`' once detection
  /// has evidence.
  String? _chipLabel(AppStrings strings, VoiceCallState call) {
    if (call.pinnedLanguage != null) {
      return strings.voiceCallSpeakingIn(_nameOf(call.pinnedLanguage!));
    }
    if (call.userLanguage != null) {
      return strings.voiceCallDetectedLanguage(_nameOf(call.userLanguage!));
    }
    return null;
  }

  String _nameOf(String code) => voiceLanguageByCode(code)?.englishName ?? code;
}

/// v1.71.0 — the live call duration (mm:ss), ticking once a second.
/// The timer lives in this leaf widget so the rest of the panel never
/// rebuilds on the tick.
class _CallDurationText extends StatefulWidget {
  const _CallDurationText({super.key, required this.startedAt});

  final int startedAt;

  @override
  State<_CallDurationText> createState() => _CallDurationTextState();
}

class _CallDurationTextState extends State<_CallDurationText> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  String _label() {
    final int elapsed =
        (DateTime.now().millisecondsSinceEpoch - widget.startedAt) ~/ 1000;
    if (elapsed < 0) return '0:00';
    final int m = elapsed ~/ 60;
    final int s = elapsed % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return Text(
      _label(),
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      ),
    );
  }
}
