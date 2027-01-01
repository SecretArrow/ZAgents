import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../services/background_service.dart';
import '../theme.dart';
import 'cron_jobs_screen.dart';

/// v1.72.0 — the "Automation & Background" category of the Settings hub:
/// the Cron jobs manager tile plus the background-behavior switches
/// (automation, run-in-background, standby, notify-on-done) and the
/// battery-reliability tile. Pure reorganization of the former
/// single-page Settings screen — every key and behavior is kept
/// verbatim; the switches still write through [SettingsController] so
/// they stay in sync with their twins on the AI Behavior screen.
class SettingsAutomationScreen extends ConsumerStatefulWidget {
  const SettingsAutomationScreen({super.key});

  @override
  ConsumerState<SettingsAutomationScreen> createState() =>
      _SettingsAutomationScreenState();
}

class _SettingsAutomationScreenState
    extends ConsumerState<SettingsAutomationScreen> {
  /// Android battery-optimization state (v1.28.0): null until the first
  /// platform query resolves; drives the Background reliability tile.
  bool? _batteryExempted;

  @override
  void initState() {
    super.initState();
    _refreshBatteryState();
  }

  Future<void> _refreshBatteryState() async {
    try {
      final bool exempted = await ref
          .read(backgroundRunServiceProvider)
          .isIgnoringBatteryOptimization();
      if (mounted) setState(() => _batteryExempted = exempted);
    } catch (_) {
      // Platform without the query (tests/OEM): tile stays neutral.
    }
  }

  Future<void> _requestBatteryExemption() async {
    try {
      await ref
          .read(backgroundRunServiceProvider)
          .requestIgnoreBatteryOptimization();
    } catch (_) {
      // Never surface as an app error.
    }
    // The system dialog may take a moment; re-query after returning.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (mounted) await _refreshBatteryState();
  }

  void _commit({
    bool? automationEnabled,
    bool? runInBackground,
    bool? backgroundStandby,
    bool? notifyOnDone,
  }) {
    final AppSettings current = ref.read(settingsProvider);
    ref
        .read(settingsProvider.notifier)
        .update(
          current.copyWith(
            automationEnabled: automationEnabled,
            runInBackground: runInBackground,
            backgroundStandby: backgroundStandby,
            notifyOnDone: notifyOnDone,
          ),
        );
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatAutomation)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Cron jobs (v1.49.9) ------------------------------------------
            // Scheduled tasks: Telegram messages, local notifications and
            // headless agent runs on cron schedules. The tile opens the
            // full-screen manager (unbounded job list + run history).
            _sectionTitle(strings.cronSectionTitle),
            _card(
              context,
              child: ListTile(
                key: const Key('cron-jobs-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.schedule_rounded),
                title: Text(strings.cronTileTitle),
                subtitle: Text(
                  strings.cronTileSubtitle,
                  style: TextStyle(fontSize: 12, color: palette.muted),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const CronJobsScreen(),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),

            // -- Background behavior ------------------------------------------
            // The agent card's background half, re-surfaced next to the
            // scheduler where users look for it.
            _sectionTitle(strings.settingsCatAutomation),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  SwitchListTile(
                    key: const Key('automation-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.automationTitle),
                    subtitle: Text(
                      strings.automationSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.automationEnabled,
                    onChanged: (bool value) =>
                        _commit(automationEnabled: value),
                  ),
                  SwitchListTile(
                    key: const Key('background-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.runInBackgroundTitle),
                    subtitle: Text(
                      strings.runInBackgroundSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.runInBackground,
                    onChanged: (bool value) => _commit(runInBackground: value),
                  ),
                  // v1.67.0 — assistant standby: the persistent hold that
                  // keeps cron firing on time while the app is minimized;
                  // HomeShell's listener applies the change to the service.
                  SwitchListTile(
                    key: const Key('standby-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.standbyToggleTitle),
                    subtitle: Text(
                      strings.standbyToggleSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.backgroundStandby,
                    onChanged: (bool value) =>
                        _commit(backgroundStandby: value),
                  ),
                  SwitchListTile(
                    key: const Key('notify-on-done-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.notifyOnDoneTitle),
                    subtitle: Text(
                      strings.notifyOnDoneSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.notifyOnDone,
                    onChanged: (bool value) => _commit(notifyOnDone: value),
                  ),
                  ListTile(
                    key: const Key('battery-reliability-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _batteryExempted == true
                          ? Icons.battery_saver_rounded
                          : Icons.battery_alert_rounded,
                      size: 22,
                      color: _batteryExempted == true
                          ? const Color(0xFF2E9E5B)
                          : null,
                    ),
                    title: Text(strings.batteryTitle),
                    subtitle: Text(
                      _batteryExempted == true
                          ? strings.batteryExempted
                          : strings.batteryRestricted,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    onTap: _requestBatteryExemption,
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
