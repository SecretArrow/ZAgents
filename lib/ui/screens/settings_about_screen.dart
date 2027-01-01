import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../services/update_checker.dart' show UpdateCheckResult;
import '../theme.dart';
import 'about_screen.dart';
import 'help_screen.dart';

/// v1.72.0 — the "About & Updates" category of the Settings hub: the
/// Help guide tile, the About tile and the update-check controls
/// (check-on-start switch + check-now tile). Pure reorganization of
/// the former single-page Settings screen — every key and behavior is
/// kept verbatim; the Help tile stays ABOVE the About tile.
class SettingsAboutScreen extends ConsumerWidget {
  const SettingsAboutScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatAbout)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Help & About ------------------------------------------------
            _sectionTitle(strings.helpAboutSection),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  // v1.41.5 — the complete user guide lives on its own
                  // screen; the tile sits ABOVE About, as requested.
                  ListTile(
                    key: const Key('help-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.help_outline_rounded),
                    title: Text(strings.helpTileTitle),
                    subtitle: Text(
                      strings.helpTileSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const HelpScreen(),
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  ListTile(
                    key: const Key('about-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.info_outline_rounded),
                    title: Text(strings.aboutTileTitle),
                    subtitle: Text(
                      strings.aboutTileSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const AboutScreen(),
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  // v1.44.0 — update check controls. Sideloaded APKs have
                  // no store to nudge; the banner + this tile are the
                  // only update signals.
                  SwitchListTile(
                    key: const Key('check-updates-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.checkUpdatesOnStart),
                    value: settings.checkUpdatesOnStart,
                    onChanged: (bool value) =>
                        _commit(ref, checkUpdatesOnStart: value),
                  ),
                  ListTile(
                    key: const Key('check-updates-now-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.system_update_rounded),
                    title: Text(strings.checkUpdatesNow),
                    subtitle: Text(
                      _updateSubtitle(ref, strings),
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing:
                        ref.watch(
                          updateCheckProvider.select(
                            (UpdateCheckState s) => s.checking,
                          ),
                        )
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.chevron_right_rounded),
                    onTap: () =>
                        ref.read(updateCheckProvider.notifier).checkNow(),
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
void _commit(WidgetRef ref, {bool? checkUpdatesOnStart}) {
  final AppSettings current = ref.read(settingsProvider);
  ref
      .read(settingsProvider.notifier)
      .update(current.copyWith(checkUpdatesOnStart: checkUpdatesOnStart));
}

/// Subtitle of the "Check for updates now" tile — reflects the last
/// check (or the running version when none has completed yet).
String _updateSubtitle(WidgetRef ref, AppStrings strings) {
  final UpdateCheckState state = ref.watch(updateCheckProvider);
  if (state.checking) return strings.updateChecking;
  final UpdateCheckResult? result = state.result;
  if (result == null) return kAppVersion;
  if (!result.ok) return strings.updateCheckFailed;
  if (result.updateAvailable) {
    return '${strings.updateBannerTitle} — ${result.latestTag}';
  }
  return '${strings.updateUpToDate} ($kAppVersion)';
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
