import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_strings.dart';
import '../theme.dart';
import 'voice_settings_screen.dart';

/// v1.72.0 — the "Voice" category of the Settings hub. The voice-call
/// settings tile used to sit INSIDE the OpenCode engine-gated block on
/// the single-page Settings screen (an accidental gate — voice calls
/// work with every provider); here it is UNCONDITIONAL. Key and
/// behavior are kept verbatim.
class SettingsVoiceScreen extends ConsumerWidget {
  const SettingsVoiceScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatVoice)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Voice (v1.58.0) ------------------------------------------
            // The multilingual voice-call settings: auto language
            // detection, response language, TTS voice and rate,
            // translation mode.
            _card(
              context,
              child: ListTile(
                key: const Key('voice-settings-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.record_voice_over_outlined),
                title: Text(strings.voiceSettingsTitle),
                subtitle: Text(
                  strings.voiceEntryCallHint,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const VoiceSettingsScreen(),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

Widget _card(BuildContext context, {required Widget child}) => Container(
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
