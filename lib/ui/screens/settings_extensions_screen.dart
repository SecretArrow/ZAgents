import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../theme.dart';
import 'modules_screen.dart';
import 'skills_screen.dart';

/// v1.72.0 — the "Extensions" category of the Settings hub: the Skills
/// manager tile and the Modules manager tile with the device-commands
/// master switch. Pure reorganization of the former single-page
/// Settings screen — every key and behavior is kept verbatim.
class SettingsExtensionsScreen extends ConsumerWidget {
  const SettingsExtensionsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatExtensions)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Skills (v1.49.0) --------------------------------------------
            // Manager for installed skills: install from URL / ZIP, bundled
            // one-tap installs, per-skill enable + config (secrets encrypted
            // and masked), inspector, update, remove. Mirrors the Modules
            // manager card right below.
            _sectionTitle(strings.skillsTitle),
            _card(
              context,
              child: ListTile(
                key: const Key('skills-manager-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.auto_awesome_rounded),
                title: Text(strings.skillsTitle),
                subtitle: Text(
                  strings.skillsSubtitle,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const SkillsScreen()),
                ),
              ),
            ),
            const SizedBox(height: 16),

            // -- Modules (plugins) ------------------------------------------
            _sectionTitle(strings.modulesTitle),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  ListTile(
                    key: const Key('modules-manager-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.extension_rounded),
                    title: Text(strings.modulesTitle),
                    subtitle: Text(
                      strings.modulesEmptyHint,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ModulesScreen(),
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  // v1.31.0 — master switch for the module `device`
                  // capability (zagents.device.shell). Off by default:
                  // rooted phones only, activation consent still applies.
                  SwitchListTile(
                    key: const Key('device-commands-switch'),
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(Icons.developer_mode_rounded),
                    title: Text(strings.deviceCommandsTitle),
                    subtitle: Text(
                      strings.deviceCommandsSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.deviceCommandsEnabled,
                    onChanged: (bool value) =>
                        _commit(ref, deviceCommandsEnabled: value),
                  ),
                ],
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

/// Same provider-write semantics as the old single-page _commit: null
/// params keep the current value ([AppSettings.copyWith] uses ??).
void _commit(WidgetRef ref, {bool? deviceCommandsEnabled}) {
  final AppSettings current = ref.read(settingsProvider);
  ref
      .read(settingsProvider.notifier)
      .update(current.copyWith(deviceCommandsEnabled: deviceCommandsEnabled));
}

Widget _sectionTitle(String text) => Padding(
  padding: const EdgeInsets.only(bottom: 8, left: 4),
  child: Text(
    text.toUpperCase(),
    style: const TextStyle(
      fontSize: 11,
      letterSpacing: 1.2,
      fontWeight: FontWeight.w700,
      color: kMutedTextColor,
    ),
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
