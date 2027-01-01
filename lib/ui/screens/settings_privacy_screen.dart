import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../models/models.dart';
import '../../models/user_agent.dart';
import '../../services/app_lock_service.dart';
import '../theme.dart';
import '../widgets/app_message.dart';

/// v1.72.0 — the "Privacy & Security" category of the Settings hub:
/// the app lock card (with its PIN setup dialog) and the User Agent /
/// network-identity card (UA mode, current UA preview + rotate,
/// ask-random-UA, IP-switch warning). Pure reorganization of the
/// former single-page Settings screen — every key and behavior is
/// kept verbatim.
class SettingsPrivacyScreen extends ConsumerStatefulWidget {
  const SettingsPrivacyScreen({super.key});

  @override
  ConsumerState<SettingsPrivacyScreen> createState() =>
      _SettingsPrivacyScreenState();
}

class _SettingsPrivacyScreenState extends ConsumerState<SettingsPrivacyScreen> {
  void _commit({
    bool? appLockEnabled,
    bool? askRandomUa,
    bool? ipSwitchWarnEnabled,
    UaMode? uaMode,
  }) {
    final AppSettings current = ref.read(settingsProvider);
    ref
        .read(settingsProvider.notifier)
        .update(
          current.copyWith(
            appLockEnabled: appLockEnabled,
            askRandomUa: askRandomUa,
            ipSwitchWarnEnabled: ipSwitchWarnEnabled,
            uaMode: uaMode,
          ),
        );
  }

  /// App lock toggle (v1.18.0): enabling walks through a set-PIN dialog
  /// (4-8 digits, entered twice); disabling confirms and wipes the PIN.
  Future<void> _toggleAppLock(BuildContext context, bool enable) async {
    final AppStrings strings = stringsOf(context);
    final AppLockService lock = ref.read(appLockServiceProvider);
    if (!enable) {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(strings.appLockEnableTitle),
          content: Text(strings.appLockDisableConfirm),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(strings.menu),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      await lock.clearPin();
      _commit(appLockEnabled: false);
      return;
    }
    final String? pin = await _askPin(context, strings);
    if (pin == null) return;
    final bool stored = await lock.setPin(pin);
    if (!stored) {
      if (context.mounted) {
        showAppMessage(context, strings.appLockPinTooShort);
      }
      return;
    }
    _commit(appLockEnabled: true);
  }

  /// PIN entry + confirmation dialog for enabling the lock. Returns the
  /// accepted PIN, or null when cancelled/mismatched. Validation problems
  /// render INLINE inside the dialog (v1.49.6) instead of stacking a
  /// second dialog on top of it.
  Future<String?> _askPin(BuildContext context, AppStrings strings) =>
      showDialog<String>(
        context: context,
        builder: (BuildContext dialogContext) => _PinSetupDialog(strings),
      );

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final AppSettings settings = ref.watch(settingsProvider);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatPrivacy)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- App lock (v1.18.0) ----------------------------------------
            _sectionTitle(strings.appLockSection),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  SwitchListTile(
                    key: const Key('app-lock-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(strings.appLockEnableTitle),
                    subtitle: Text(
                      strings.appLockEnableSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.appLockEnabled,
                    onChanged: (bool value) => _toggleAppLock(context, value),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- User Agent --------------------------------------------------
            // The network identity: which UA string the device shows the
            // outside world while chatting.
            _sectionTitle(strings.uaSection),
            _card(
              context,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  DropdownButtonFormField<UaMode>(
                    key: const Key('ua-mode-dropdown'),
                    initialValue: settings.uaMode,
                    // v1.72.0: constrain the closed button to the field
                    // width — on narrow screens the intrinsic-width
                    // selected label (e.g. 'Auto (device default)')
                    // overflowed the row. Pure layout fix; the menu and
                    // the selection behavior are unchanged.
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: strings.uaModeTitle,
                      helperMaxLines: 3,
                    ),
                    items: <DropdownMenuItem<UaMode>>[
                      DropdownMenuItem<UaMode>(
                        value: UaMode.auto,
                        child: Text(strings.uaModeAuto),
                      ),
                      DropdownMenuItem<UaMode>(
                        value: UaMode.desktop,
                        child: Text(strings.uaModeDesktop),
                      ),
                      DropdownMenuItem<UaMode>(
                        value: UaMode.android,
                        child: Text(strings.uaModeAndroid),
                      ),
                    ],
                    onChanged: (UaMode? mode) {
                      if (mode != null) _commit(uaMode: mode);
                    },
                  ),
                  const SizedBox(height: 4),
                  Text(
                    strings.uaModeHint,
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.muted,
                      height: 1.4,
                    ),
                  ),
                  const Divider(height: 20),
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.devices_rounded,
                        size: 20,
                        color: palette.muted,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              strings.uaCurrentLabel,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              ref
                                  .read(userAgentManagerProvider)
                                  .resolve(settings.uaMode)
                                  .label,
                              key: const Key('ua-current-preview'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: palette.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: const Key('ua-rotate-button'),
                        tooltip: strings.uaRotateTooltip,
                        icon: const Icon(Icons.autorenew_rounded),
                        onPressed: () async {
                          await ref
                              .read(userAgentManagerProvider)
                              .rotate(settings.uaMode);
                        },
                      ),
                    ],
                  ),
                  const Divider(height: 20),
                  SwitchListTile(
                    key: const Key('ask-random-ua-switch'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(strings.uaAskRandomTitle),
                    subtitle: Text(
                      strings.uaAskRandomSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.askRandomUa,
                    onChanged: (bool value) => _commit(askRandomUa: value),
                  ),
                  const Divider(height: 20),
                  // v1.48.0 — chat-switch IP guard. Kept in the User Agent
                  // (network identity) card on purpose: together with the
                  // UA pick it governs the fingerprint the device shows the
                  // outside world while chatting.
                  SwitchListTile(
                    key: const Key('ip-switch-warn-switch'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(strings.ipSwitchWarnTitle),
                    subtitle: Text(
                      strings.ipSwitchWarnSubtitle,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    value: settings.ipSwitchWarnEnabled,
                    onChanged: (bool value) =>
                        _commit(ipSwitchWarnEnabled: value),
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

/// PIN setup dialog with INLINE validation (v1.49.6): too-short pins and
/// mismatched confirmations show an error line inside this dialog instead
/// of stacking feedback dialogs on top of it.
class _PinSetupDialog extends StatefulWidget {
  const _PinSetupDialog(this.strings);

  final AppStrings strings;

  @override
  State<_PinSetupDialog> createState() => _PinSetupDialogState();
}

class _PinSetupDialogState extends State<_PinSetupDialog> {
  final TextEditingController _pin = TextEditingController();
  final TextEditingController _confirm = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _submit() {
    final String value = _pin.text.trim();
    if (value.length < 4 || value.length > 8) {
      setState(() => _error = widget.strings.appLockPinTooShort);
      return;
    }
    if (value != _confirm.text.trim()) {
      setState(() => _error = widget.strings.appLockPinMismatch);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = widget.strings;
    return AlertDialog(
      title: Text(strings.appLockSetPinTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TextField(
            key: const Key('lock-set-pin-field'),
            controller: _pin,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            onChanged: (String _) {
              if (_error != null) setState(() => _error = null);
            },
            decoration: InputDecoration(
              labelText: strings.appLockPinField,
              counterText: '',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('lock-confirm-pin-field'),
            controller: _confirm,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            onChanged: (String _) {
              if (_error != null) setState(() => _error = null);
            },
            decoration: InputDecoration(
              labelText: strings.appLockConfirmPin,
              counterText: '',
            ),
          ),
          // Inline error slot — reserves nothing when there is no error so
          // the dialog geometry stays stable.
          if (_error != null)
            Padding(
              key: const Key('lock-pin-error'),
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.error_outline,
                    size: 16,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.cancel),
        ),
        FilledButton(
          key: const Key('lock-save-pin'),
          onPressed: _submit,
          child: Text(strings.appLockSetPinTitle),
        ),
      ],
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
