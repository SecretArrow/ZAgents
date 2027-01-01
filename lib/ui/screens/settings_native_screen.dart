import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../services/opencode_native_runtime.dart'
    show OpenCodeNativePhase, OpenCodeNativeRuntime, OpenCodeNativeState;
import '../theme.dart';
import '../widgets/app_message.dart';
import 'about_screen.dart' show kAppVersion;
import 'ubuntu_files_screen.dart';

/// v1.72.0 — the "OpenCode Native" category of the Settings hub. The
/// whole embedded-machine card moved VERBATIM from the single-page
/// Settings screen (status tile, Install/Start/Stop, download progress,
/// boot log, Uninstall confirmation, copy-error and the Ubuntu files
/// browser), together with its runtime-action helpers.
class SettingsNativeScreen extends ConsumerStatefulWidget {
  const SettingsNativeScreen({super.key});

  @override
  ConsumerState<SettingsNativeScreen> createState() =>
      _SettingsNativeScreenState();
}

class _SettingsNativeScreenState extends ConsumerState<SettingsNativeScreen> {
  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatNative)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- OpenCode Native (v1.68.0) -----------------------------------
            // The EMBEDDED machine: Ubuntu 26.04 (arm64) inside proot,
            // provisioned with python3 + nodejs + the opencode CLI and
            // running `opencode serve` on 127.0.0.1:4097. Install once
            // (~700 MB), Start/Stop at will; chat requests auto-boot it.
            _sectionTitle(strings.opencodeNativeSectionTitle),
            _card(context, child: _openCodeNativeCard(strings, palette)),
            const SizedBox(height: 16),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  /// v1.68.0 — the embedded OpenCode Native machine card: phase-driven
  /// status line, Install / Start / Stop actions, download progress, the
  /// boot log while the first start provisions (apt + opencode install)
  /// and Uninstall behind a confirmation. A nested [Consumer] keeps the
  /// per-log-line rebuilds INSIDE this card — nothing else on the screen
  /// repaints while the machine boots.
  Widget _openCodeNativeCard(AppStrings strings, ZPalette palette) {
    return Consumer(
      builder: (BuildContext context, WidgetRef ref, _) {
        final AppStrings s = stringsOf(context);
        final OpenCodeNativeRuntime runtime = ref.watch(
          opencodeNativeRuntimeProvider,
        );
        final OpenCodeNativeState native =
            ref.watch(opencodeNativeStateProvider).value ?? runtime.state;

        final String statusText = switch (native.phase) {
          OpenCodeNativePhase.notInstalled =>
            s.opencodeNativeStatusNotInstalled,
          OpenCodeNativePhase.installing => s.opencodeNativeStatusInstalling,
          OpenCodeNativePhase.stopped => s.opencodeNativeStatusStopped,
          OpenCodeNativePhase.starting => s.opencodeNativeStatusStarting,
          OpenCodeNativePhase.running => s.opencodeNativeStatusRunning,
          OpenCodeNativePhase.error => s.opencodeNativeStatusError,
        };
        final bool busy =
            native.phase == OpenCodeNativePhase.installing ||
            native.phase == OpenCodeNativePhase.starting ||
            runtime.isBusy;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              s.opencodeNativeSectionSubtitle,
              style: TextStyle(fontSize: 12, color: palette.muted),
            ),
            const SizedBox(height: 8),
            ListTile(
              key: const Key('opencode-native-status-tile'),
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                switch (native.phase) {
                  OpenCodeNativePhase.running => Icons.terminal_rounded,
                  OpenCodeNativePhase.error => Icons.error_outline_rounded,
                  OpenCodeNativePhase.installing ||
                  OpenCodeNativePhase.starting => Icons.hourglass_top_rounded,
                  _ => Icons.dns_rounded,
                },
                size: 24,
                color: native.phase == OpenCodeNativePhase.running
                    ? kAccentColor
                    : palette.muted,
              ),
              title: Text(statusText, style: const TextStyle(fontSize: 15)),
              subtitle: native.message.isEmpty
                  ? null
                  : Text(
                      native.message,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
              trailing: native.progress != null
                  ? SizedBox(
                      width: 48,
                      child: Text(
                        '${(native.progress! * 100).round()}%',
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: palette.muted,
                        ),
                      ),
                    )
                  : busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : null,
            ),
            if (native.phase == OpenCodeNativePhase.installing &&
                native.progress != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: LinearProgressIndicator(value: native.progress),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                if (native.phase == OpenCodeNativePhase.notInstalled)
                  FilledButton.icon(
                    key: const Key('opencode-native-install-btn'),
                    onPressed: busy
                        ? null
                        : () => _runNativeAction(runtime.install),
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: Text(s.opencodeNativeInstallAction),
                  ),
                if (native.phase == OpenCodeNativePhase.stopped ||
                    native.phase == OpenCodeNativePhase.error)
                  FilledButton.tonalIcon(
                    key: const Key('opencode-native-start-btn'),
                    onPressed: busy
                        ? null
                        : () => _runNativeAction(runtime.start),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: Text(s.opencodeNativeStartAction),
                  ),
                if (native.phase == OpenCodeNativePhase.running)
                  FilledButton.tonalIcon(
                    key: const Key('opencode-native-stop-btn'),
                    onPressed: () => _runNativeAction(runtime.stop),
                    icon: const Icon(Icons.stop_rounded, size: 18),
                    label: Text(s.opencodeNativeStopAction),
                  ),
                if (native.phase != OpenCodeNativePhase.notInstalled)
                  TextButton(
                    key: const Key('opencode-native-uninstall-btn'),
                    onPressed: busy ? null : () => _confirmNativeUninstall(s),
                    child: Text(s.opencodeNativeUninstallAction),
                  ),
                // v1.70.2 — one tap copies the error + install/boot log:
                // a failed install is diagnosable from the pasted text
                // alone, no re-download guessing games.
                if (native.phase == OpenCodeNativePhase.error)
                  IconButton(
                    key: const Key('opencode-native-copy-error'),
                    tooltip: 'Copy error + log',
                    onPressed: () {
                      final String text =
                          'ZAgents OpenCode Native error report\n'
                          'version: $kAppVersion\n'
                          'message: ${native.message}\n\n'
                          'log:\n${native.logTail}';
                      Clipboard.setData(ClipboardData(text: text));
                      showAppMessage(context, 'Error + log copied');
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                  ),
                // v1.71.0 — the Ubuntu file manager entry: browse the
                // embedded machine's files (AI output, home, full root)
                // and copy them into a chat's Files workspace.
                if (native.phase != OpenCodeNativePhase.notInstalled)
                  IconButton(
                    key: const Key('opencode-native-browse-files'),
                    tooltip: s.ubuntuFilesTitle,
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const UbuntuFilesScreen(),
                      ),
                    ),
                    icon: const Icon(Icons.folder_open_rounded, size: 18),
                  ),
              ],
            ),
            if ((native.phase == OpenCodeNativePhase.starting ||
                    native.phase == OpenCodeNativePhase.installing ||
                    native.phase == OpenCodeNativePhase.error) &&
                native.logTail.trim().isNotEmpty)
              Theme(
                data: Theme.of(context)
                    .copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  key: const Key('opencode-native-log'),
                  tilePadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    s.opencodeNativeLogTile,
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.muted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  children: <Widget>[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: palette.muted.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SingleChildScrollView(
                        child: Text(
                          native.logTail,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  /// Runs one runtime action, reporting a failure as a dialog (the
  /// runtime degrades to error states for EXPECTED failures, so an
  /// exception here is a genuine surprise worth showing verbatim).
  Future<void> _runNativeAction(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(stringsOf(dialogContext).opencodeNativeStatusError),
          content: Text('$e'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    }
  }

  /// Uninstall is destructive (~700 MB gone) — it gets a confirmation
  /// dialog in the app's language, mirroring the backup-restore prompts.
  Future<void> _confirmNativeUninstall(AppStrings strings) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(strings.opencodeNativeUninstallTitle),
        content: Text(strings.opencodeNativeUninstallBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(stringsOf(dialogContext).cancel),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(strings.opencodeNativeUninstallAction),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _runNativeAction(ref.read(opencodeNativeRuntimeProvider).uninstall);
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
