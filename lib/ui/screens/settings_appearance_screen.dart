import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../theme.dart';
import 'avatar_settings_screen.dart';

/// v1.72.0 — the "Appearance & Language" category of the Settings hub:
/// the theme-mode picker, the UI language radios and the Avatar
/// companion section (visibility switch + media manager tile). Pure
/// reorganization of the former single-page Settings screen — every
/// key and behavior is kept verbatim.
class SettingsAppearanceScreen extends ConsumerWidget {
  const SettingsAppearanceScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatAppearance)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Appearance ------------------------------------------------
            _sectionTitle(strings.appearanceSection),
            _card(
              context,
              child: SegmentedButton<ThemeModeSetting>(
                key: const Key('theme-mode-segmented'),
                segments: <ButtonSegment<ThemeModeSetting>>[
                  ButtonSegment<ThemeModeSetting>(
                    value: ThemeModeSetting.light,
                    icon: const Icon(Icons.light_mode_outlined, size: 18),
                    label: Text(strings.themeLight),
                  ),
                  ButtonSegment<ThemeModeSetting>(
                    value: ThemeModeSetting.dark,
                    icon: const Icon(Icons.dark_mode_outlined, size: 18),
                    label: Text(strings.themeDark),
                  ),
                  ButtonSegment<ThemeModeSetting>(
                    value: ThemeModeSetting.system,
                    icon: const Icon(Icons.settings_suggest_outlined, size: 18),
                    label: Text(strings.themeSystem),
                  ),
                ],
                selected: <ThemeModeSetting>{settings.themeMode},
                onSelectionChanged: (Set<ThemeModeSetting> selection) =>
                    _commit(ref, themeMode: selection.first),
              ),
            ),
            const SizedBox(height: 16),

            // -- Language --------------------------------------------------
            _sectionTitle(strings.languageSection),
            _card(
              context,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    strings.languageSubtitle,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  RadioGroup<String>(
                    groupValue: settings.languageCode,
                    onChanged: (String? code) =>
                        _commit(ref, languageCode: code ?? 'en'),
                    child: Column(
                      children: <Widget>[
                        RadioListTile<String>(
                          key: const Key('lang-en'),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: Text(strings.englishOption),
                          value: 'en',
                        ),
                        RadioListTile<String>(
                          key: const Key('lang-id'),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: Text(strings.indonesianOption),
                          value: 'id',
                        ),
                        // v1.54.0 — Spanish ships its full bundle
                        // (AppStringsEs); the row follows the same
                        // native-name convention as Bahasa Indonesia.
                        RadioListTile<String>(
                          key: const Key('lang-es'),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: Text(strings.spanishOption),
                          value: 'es',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Avatar companion (v1.61.0) -----------------------------
            // The floating chat bubble: master show/hide switch + the
            // per-activity media manager (photo/GIF/video per action,
            // from camera or local files, drag position remembered).
            _sectionTitle(strings.avatarSectionTitle),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  Consumer(
                    builder: (BuildContext context, WidgetRef ref, _) {
                      final bool enabled = ref.watch(
                        avatarProvider.select((s) => s.enabled),
                      );
                      return SwitchListTile(
                        key: const Key('avatar-visibility-toggle'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(strings.avatarShowTitle),
                        subtitle: Text(
                          strings.avatarShowSubtitle,
                          style: TextStyle(fontSize: 12, color: palette.muted),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        value: enabled,
                        onChanged: (bool value) =>
                            ref.read(avatarProvider.notifier).setEnabled(value),
                      );
                    },
                  ),
                  ListTile(
                    key: const Key('avatar-media-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.face_6_rounded),
                    title: Text(strings.avatarTileTitle),
                    subtitle: Text(
                      strings.avatarTileSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const AvatarSettingsScreen(),
                      ),
                    ),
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
void _commit(
  WidgetRef ref, {
  ThemeModeSetting? themeMode,
  String? languageCode,
}) {
  final AppSettings current = ref.read(settingsProvider);
  ref
      .read(settingsProvider.notifier)
      .update(
        current.copyWith(themeMode: themeMode, languageCode: languageCode),
      );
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
