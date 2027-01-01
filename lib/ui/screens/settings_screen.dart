import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_strings.dart';
import '../theme.dart';
import 'settings_about_screen.dart';
import 'settings_ai_screen.dart';
import 'settings_appearance_screen.dart';
import 'settings_automation_screen.dart';
import 'settings_connection_screen.dart';
import 'settings_data_screen.dart';
import 'settings_extensions_screen.dart';
import 'settings_native_screen.dart';
import 'settings_privacy_screen.dart';
import 'settings_voice_screen.dart';

/// v1.72.0 — Settings is a HUB: one card per category, each pushing a
/// dedicated sub-screen (MaterialPageRoute). The former single-page
/// screen had grown to 19 inline sections; the hub restores a
/// one-glance overview while every tile, key and behavior moves
/// VERBATIM into its category screen:
///
///  - Connection & Providers → [SettingsConnectionScreen]
///  - AI Behavior             → [SettingsAiScreen]
///  - Voice                   → [SettingsVoiceScreen]
///  - OpenCode Native         → [SettingsNativeScreen]
///  - Automation & Background → [SettingsAutomationScreen]
///  - Appearance & Language   → [SettingsAppearanceScreen]
///  - Privacy & Security      → [SettingsPrivacyScreen]
///  - Data                    → [SettingsDataScreen]
///  - Extensions              → [SettingsExtensionsScreen]
///  - About & Updates         → [SettingsAboutScreen]
///
/// All writes still go through [SettingsController] inside the
/// sub-screens — this screen performs no settings mutations itself.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(strings.settings)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            _hubTile(
              context,
              key: const Key('settings-hub-connection'),
              icon: Icons.hub_outlined,
              title: strings.settingsCatConnection,
              builder: (_) => const SettingsConnectionScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-ai'),
              icon: Icons.psychology_outlined,
              title: strings.settingsCatAi,
              builder: (_) => const SettingsAiScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-voice'),
              icon: Icons.mic_rounded,
              title: strings.settingsCatVoice,
              builder: (_) => const SettingsVoiceScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-native'),
              icon: Icons.dns_rounded,
              title: strings.settingsCatNative,
              builder: (_) => const SettingsNativeScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-automation'),
              icon: Icons.schedule_rounded,
              title: strings.settingsCatAutomation,
              builder: (_) => const SettingsAutomationScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-appearance'),
              icon: Icons.palette_outlined,
              title: strings.settingsCatAppearance,
              builder: (_) => const SettingsAppearanceScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-privacy'),
              icon: Icons.lock_outline_rounded,
              title: strings.settingsCatPrivacy,
              builder: (_) => const SettingsPrivacyScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-data'),
              icon: Icons.folder_rounded,
              title: strings.settingsCatData,
              builder: (_) => const SettingsDataScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-extensions'),
              icon: Icons.extension_outlined,
              title: strings.settingsCatExtensions,
              builder: (_) => const SettingsExtensionsScreen(),
            ),
            const SizedBox(height: 16),
            _hubTile(
              context,
              key: const Key('settings-hub-about'),
              icon: Icons.info_outline_rounded,
              title: strings.settingsCatAbout,
              builder: (_) => const SettingsAboutScreen(),
            ),
            const SizedBox(height: 16),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// One hub card: icon + category title + chevron; tapping pushes the
/// category's sub-screen. Same visual style as the sub-screens' cards.
Widget _hubTile(
  BuildContext context, {
  required Key key,
  required IconData icon,
  required String title,
  required WidgetBuilder builder,
}) => _card(
  context,
  child: ListTile(
    key: key,
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon),
    title: Text(title),
    trailing: const Icon(Icons.chevron_right_rounded),
    onTap: () =>
        Navigator.of(context).push(MaterialPageRoute<void>(builder: builder)),
  ),
);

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
