import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../services/background_service.dart';
import '../../services/opencode_client.dart'
    show OpenCodeControlMode, tryParseOpenCodeControlMode;
import '../theme.dart';
import 'opencode_tasks_screen.dart';

/// v1.72.0 — the "AI Behavior" category of the Settings hub: the agent
/// card (agent mode, automation, background, standby, notify, battery
/// reliability, run-until-done, plan-first, auto-title, max-steps), the
/// auto-retry card and the engine-gated OpenCode execution block
/// (control mode, execution toggle, tasks manager). Pure reorganization
/// of the former single-page Settings screen — every key and the engine
/// gating logic are kept verbatim.
class SettingsAiScreen extends ConsumerStatefulWidget {
  const SettingsAiScreen({super.key});

  @override
  ConsumerState<SettingsAiScreen> createState() => _SettingsAiScreenState();
}

class _SettingsAiScreenState extends ConsumerState<SettingsAiScreen> {
  late final TextEditingController _maxSteps;

  /// Android battery-optimization state (v1.28.0): null until the first
  /// platform query resolves; drives the Background reliability tile.
  bool? _batteryExempted;

  @override
  void initState() {
    super.initState();
    final AppSettings settings = ref.read(settingsProvider);
    _maxSteps = TextEditingController(text: '${settings.maxSteps}');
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

  @override
  void dispose() {
    _maxSteps.dispose();
    super.dispose();
  }

  void _commit({
    bool? agentMode,
    bool? automationEnabled,
    bool? runUntilDone,
    bool? planFirst,
    bool? runInBackground,
    bool? backgroundStandby,
    bool? autoTitle,
    bool? notifyOnDone,
    bool? autoRetryEnabled,
    Object? autoRetryAttempts,
    Object? autoRetryDelay,
    Object? maxSteps,
    bool? opencodeExecutionMode,
    String? opencodeControlMode,
  }) {
    final AppSettings current = ref.read(settingsProvider);
    ref
        .read(settingsProvider.notifier)
        .update(
          current.copyWith(
            agentMode: agentMode,
            automationEnabled: automationEnabled,
            runUntilDone: runUntilDone,
            planFirst: planFirst,
            runInBackground: runInBackground,
            backgroundStandby: backgroundStandby,
            autoTitle: autoTitle,
            notifyOnDone: notifyOnDone,
            autoRetryEnabled: autoRetryEnabled,
            autoRetryAttempts: autoRetryAttempts ?? current.autoRetryAttempts,
            autoRetryDelay: autoRetryDelay ?? current.autoRetryDelay,
            maxSteps: maxSteps ?? current.maxSteps,
            opencodeExecutionMode:
                opencodeExecutionMode ?? current.opencodeExecutionMode,
            opencodeControlMode:
                opencodeControlMode ?? current.opencodeControlMode,
          ),
        );
    if (mounted) {
      setState(() {
        if (_maxSteps.text != '${current.maxSteps}') {
          _maxSteps.text = '${current.maxSteps}';
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatAi)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Agent -----------------------------------------------------
            _sectionTitle(strings.agentSection),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  SwitchListTile(
                    key: const Key('agent-mode-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.agentModeTitle),
                    subtitle: Text(
                      strings.agentModeSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.agentMode,
                    onChanged: (bool value) => _commit(agentMode: value),
                  ),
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
                  SwitchListTile(
                    key: const Key('run-until-done-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.runUntilDoneTitle),
                    subtitle: Text(
                      strings.runUntilDoneSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.runUntilDone,
                    onChanged: (bool value) => _commit(runUntilDone: value),
                  ),
                  SwitchListTile(
                    key: const Key('plan-first-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.planFirstTitle),
                    subtitle: Text(
                      strings.planFirstSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.planFirst,
                    onChanged: (bool value) => _commit(planFirst: value),
                  ),
                  SwitchListTile(
                    key: const Key('auto-title-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.autoTitleTitle),
                    subtitle: Text(
                      strings.autoTitleSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.autoTitle,
                    onChanged: (bool value) => _commit(autoTitle: value),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    strings.maxStepsTitle,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Slider(
                          key: const Key('max-steps-slider'),
                          min: minMaxSteps.toDouble(),
                          max: maxMaxSteps.toDouble(),
                          divisions: maxMaxSteps - minMaxSteps,
                          label: '${settings.maxSteps}',
                          value: settings.maxSteps.toDouble(),
                          // The cap is bypassed while "Run until done" is
                          // active — dim + disable the control.
                          onChanged: settings.runUntilDone
                              ? null
                              : (double value) {
                                  _maxSteps.text = '${value.round()}';
                                  _commit(maxSteps: value.round());
                                },
                        ),
                      ),
                      SizedBox(
                        width: 72,
                        child: TextField(
                          key: const Key('max-steps-field'),
                          controller: _maxSteps,
                          enabled: !settings.runUntilDone,
                          keyboardType: TextInputType.number,
                          textAlign: TextAlign.center,
                          decoration: const InputDecoration(
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 10,
                            ),
                          ),
                          onSubmitted: (String value) {
                            final int? parsed = int.tryParse(value);
                            final int clamped = clampMaxSteps(
                              parsed ?? settings.maxSteps,
                            );
                            _maxSteps.text = '$clamped';
                            _commit(maxSteps: clamped);
                          },
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      settings.runUntilDone
                          ? strings.runUntilDoneHint
                          : strings.maxStepsHint,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Auto retry (v1.30.0) -------------------------------------
            _sectionTitle(strings.autoRetrySection),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  SwitchListTile(
                    key: const Key('auto-retry-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.autoRetryTitle),
                    subtitle: Text(
                      strings.autoRetrySubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.autoRetryEnabled,
                    onChanged: (bool value) => _commit(autoRetryEnabled: value),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    strings.autoRetryAttemptsTitle,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: settings.autoRetryEnabled ? null : palette.muted,
                    ),
                  ),
                  Slider(
                    key: const Key('auto-retry-attempts-slider'),
                    min: minAutoRetryAttempts.toDouble(),
                    max: maxAutoRetryAttempts.toDouble(),
                    divisions: maxAutoRetryAttempts - minAutoRetryAttempts,
                    label: '${settings.autoRetryAttempts}',
                    value: settings.autoRetryAttempts.toDouble(),
                    onChanged: settings.autoRetryEnabled
                        ? (double value) =>
                              _commit(autoRetryAttempts: value.round())
                        : null,
                  ),
                  Text(
                    strings.autoRetryDelayTitle,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: settings.autoRetryEnabled ? null : palette.muted,
                    ),
                  ),
                  Slider(
                    key: const Key('auto-retry-delay-slider'),
                    min: minAutoRetryDelay.toDouble(),
                    max: maxAutoRetryDelay.toDouble(),
                    divisions: maxAutoRetryDelay - minAutoRetryDelay,
                    label: '${settings.autoRetryDelay}',
                    value: settings.autoRetryDelay.toDouble(),
                    onChanged: settings.autoRetryEnabled
                        ? (double value) =>
                              _commit(autoRetryDelay: value.round())
                        : null,
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      strings.autoRetryHint,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- OpenCode Serve execution mode (v1.57.0) --------------------
            // Chat tasks delegated to the connected `opencode serve` VM for
            // autonomous multi-step execution. Shown ONLY while an OpenCode
            // engine is the active provider (Serve = paired server, Native =
            // the embedded machine) — other engines never run the
            // execution path, so the tile would be a dead switch.
            if (settings.engine == LlmEngine.opencodeServe ||
                settings.engine == LlmEngine.opencodeNative) ...<Widget>[
              // -- OpenCode control mode (v1.65.0) ---------------------------
              // How much of the connected VM the OpenCode agent may
              // control. Full Control (default): the session ruleset
              // allows everything, so the agent really drives the VM —
              // shell, files, the works, no ask-gates that a headless
              // server could never answer. AI Only: a deny-all ruleset,
              // the model is sent ZERO tools and the provider behaves
              // like any other plain LLM — the VM stays untouched and
              // task delegation is refused. Flipping the mode starts a
              // FRESH server-side session per conversation on the next
              // turn (the old one ran the wrong ruleset).
              _card(
                context,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(strings.opencodeControlModeTitle),
                    const SizedBox(height: 4),
                    Text(
                      strings.opencodeControlModeSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        key: const Key('opencode-control-mode-segmented'),
                        segments: <ButtonSegment<String>>[
                          ButtonSegment<String>(
                            value: 'fullControl',
                            icon: const Icon(Icons.terminal_rounded, size: 18),
                            label: Text(strings.opencodeControlModeFull),
                          ),
                          ButtonSegment<String>(
                            value: 'aiOnly',
                            icon: const Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 18,
                            ),
                            label: Text(strings.opencodeControlModeAiOnly),
                          ),
                        ],
                        selected: <String>{
                          (tryParseOpenCodeControlMode(
                                    settings.opencodeControlMode,
                                  ) ??
                                  OpenCodeControlMode.fullControl)
                              .name,
                        },
                        onSelectionChanged: (Set<String> selection) =>
                            _commit(opencodeControlMode: selection.first),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              _card(
                context,
                child: SwitchListTile(
                  key: const Key('opencode-execution-toggle'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.opencodeExecutionTitle),
                  subtitle: Text(
                    strings.opencodeExecutionSubtitle,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  value: settings.opencodeExecutionMode,
                  onChanged: (bool value) =>
                      _commit(opencodeExecutionMode: value),
                ),
              ),
              const SizedBox(height: 16),

              // -- OpenCode Tasks (v1.57.0) ---------------------------------
              // The tasks manager: delegated objectives with journals,
              // artifacts and run/approve/deny controls. Same engine guard
              // as the toggle above — execution-mode screens only exist
              // for OpenCode Serve users.
              _card(
                context,
                child: ListTile(
                  key: const Key('opencode-tasks-tile'),
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.checklist_rounded),
                  title: Text(strings.opencodeTasksTileTitle),
                  subtitle: Text(
                    strings.opencodeTasksTileSubtitle,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const OpenCodeTasksScreen(),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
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
