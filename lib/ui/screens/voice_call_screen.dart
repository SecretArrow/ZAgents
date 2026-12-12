import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_strings.dart';
import '../../services/voice_call_controller.dart';
import '../../services/voice_languages.dart' show voiceLanguageByCode;
import '../theme.dart';

/// v1.58.0 — the full-screen voice call: a big phase indicator with the
/// detected/pinned language chip, the live transcript, the last reply,
/// an error line, and one mic button that ends the call.
///
/// The screen only RENDERS [voiceCallControllerProvider] — the call
/// itself (ready checks, the turn loop) lives in the controller. The
/// 'connecting' gate is simply the initial phase while those checks
/// run; [initState] kicks [VoiceCallController.start] once, so any
/// orchestrator-wired entry point can push this route (or call
/// [VoiceCallScreen.open]) and the call comes up on its own.
class VoiceCallScreen extends ConsumerStatefulWidget {
  const VoiceCallScreen({super.key});

  /// Entry point the orchestrator wires to buttons/menus: pushes the
  /// call route; the screen starts the call itself.
  static void open(BuildContext context) {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const VoiceCallScreen()));
  }

  @override
  ConsumerState<VoiceCallScreen> createState() => _VoiceCallScreenState();
}

class _VoiceCallScreenState extends ConsumerState<VoiceCallScreen> {
  @override
  void initState() {
    super.initState();
    // The connecting gate: start()'s ready probes are async, so every
    // state write lands after an await — never mid-build.
    ref.read(voiceCallControllerProvider.notifier).start();
  }

  Future<void> _endCall() async {
    await ref.read(voiceCallControllerProvider.notifier).end();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final TextTheme text = Theme.of(context).textTheme;
    final VoiceCallState call = ref.watch(voiceCallControllerProvider);
    final bool callOver = call.phase == VoiceCallPhase.ended;
    final String? chip = _chipLabel(strings, call);
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: Text(strings.voiceCallTitle),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: <Widget>[
              const Spacer(),
              Icon(_phaseIcon(call.phase), size: 72, color: palette.muted),
              const SizedBox(height: 12),
              Text(
                _phaseLabel(strings, call.phase),
                key: const Key('voice-phase-label'),
                style: text.displaySmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              if (call.phase == VoiceCallPhase.listening) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  strings.voiceCallTapToTalk,
                  style: text.bodyMedium?.copyWith(color: palette.muted),
                ),
              ],
              if (chip != null) ...<Widget>[
                const SizedBox(height: 16),
                Container(
                  key: const Key('voice-language-chip'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: palette.surface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: palette.border),
                  ),
                  child: Text(
                    chip,
                    style: text.bodySmall?.copyWith(color: palette.muted),
                  ),
                ),
              ],
              const SizedBox(height: 32),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      if (call.lastTranscript != null)
                        Text(
                          call.lastTranscript!,
                          key: const Key('voice-transcript'),
                          textAlign: TextAlign.center,
                          style: text.bodyMedium?.copyWith(
                            color: palette.muted,
                          ),
                        ),
                      const SizedBox(height: 16),
                      if (call.lastReply != null)
                        Text(
                          call.lastReply!,
                          key: const Key('voice-reply'),
                          textAlign: TextAlign.center,
                          style: text.titleMedium,
                        ),
                      if (call.error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 16),
                          child: Text(
                            call.error!,
                            key: const Key('voice-error'),
                            textAlign: TextAlign.center,
                            style: text.bodyMedium?.copyWith(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Semantics(
                button: true,
                label: callOver
                    ? strings.voiceCallMicOff
                    : strings.voiceCallTitle,
                child: IconButton.filled(
                  key: const Key('voice-call-end'),
                  iconSize: 32,
                  padding: const EdgeInsets.all(20),
                  onPressed: _endCall,
                  icon: Icon(
                    callOver ? Icons.mic_off_rounded : Icons.mic_rounded,
                  ),
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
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
  /// language, otherwise 'Detected language: `<lang>`' once detection has
  /// evidence.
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
