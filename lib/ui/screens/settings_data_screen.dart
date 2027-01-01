import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../services/backup_service.dart'
    show BackupAuthException, BackupRestoreResult;
import '../theme.dart';
import '../widgets/app_message.dart';
import 'files_screen.dart';

/// v1.72.0 — the "Data" category of the Settings hub: the Files
/// workspace tile and the encrypted backup & restore card (with the
/// shared passphrase dialog). Pure reorganization of the former
/// single-page Settings screen — every key and behavior is kept
/// verbatim.
class SettingsDataScreen extends ConsumerStatefulWidget {
  const SettingsDataScreen({super.key});

  @override
  ConsumerState<SettingsDataScreen> createState() => _SettingsDataScreenState();
}

class _SettingsDataScreenState extends ConsumerState<SettingsDataScreen> {
  /// Passphrase entry dialog shared by create/restore. Returns null when
  /// the user cancelled.
  Future<String?> _askPassphrase(
    BuildContext context,
    AppStrings strings,
    String title,
  ) async {
    final TextEditingController controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          key: const Key('backup-passphrase-field'),
          controller: controller,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(labelText: strings.backupPassphraseLabel),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(strings.backupCreate),
          ),
        ],
      ),
    );
  }

  /// v1.49.6: centered message dialog instead of a SnackBar — settings rows
  /// no longer shift when feedback arrives.
  void _snackHere(BuildContext context, String message) {
    showAppMessage(context, message);
  }

  Future<void> _createBackup(BuildContext context) async {
    final AppStrings strings = stringsOf(context);
    final String? passphrase = await _askPassphrase(
      context,
      strings,
      strings.backupCreate,
    );
    if (passphrase == null) return;
    if (passphrase.length < 8) {
      if (context.mounted) _snackHere(context, strings.backupPassphraseShort);
      return;
    }
    try {
      final File file = await ref
          .read(backupServiceProvider)
          .createBackup(passphrase: passphrase);
      if (context.mounted) _snackHere(context, strings.exportDone(file.path));
    } catch (_) {
      if (context.mounted) _snackHere(context, strings.backupFailed);
    }
  }

  Future<void> _restoreBackup(BuildContext context) async {
    final AppStrings strings = stringsOf(context);
    try {
      final XFile? picked = await openFile();
      if (picked == null) return;
      if (!context.mounted) return;
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(strings.backupConfirmTitle),
          content: Text(strings.backupConfirmBody),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              key: const Key('backup-confirm-restore'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(strings.backupRestore),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      if (!context.mounted) return;
      final String? passphrase = await _askPassphrase(
        context,
        strings,
        strings.backupRestore,
      );
      if (passphrase == null) return;
      if (passphrase.length < 8) {
        if (context.mounted) {
          _snackHere(context, strings.backupPassphraseShort);
        }
        return;
      }
      final BackupRestoreResult result = await ref
          .read(backupServiceProvider)
          .restore(picked.path, passphrase: passphrase);
      // Refresh every surface that mirrors the replaced state.
      await ref
          .read(settingsProvider.notifier)
          .update(ref.read(settingsRepositoryProvider).load());
      ref.invalidate(chatListProvider);
      ref.invalidate(contextListProvider);
      if (context.mounted) {
        _snackHere(
          context,
          strings.backupRestoreDone(
            result.sessions,
            result.settingsApplied,
            result.contextEntries,
          ),
        );
      }
    } on BackupAuthException {
      if (context.mounted) _snackHere(context, strings.backupWrongPassphrase);
    } catch (_) {
      if (context.mounted) _snackHere(context, strings.backupFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    return Scaffold(
      appBar: AppBar(title: Text(strings.settingsCatData)),
      body: SafeArea(
        // top:false: the AppBar already reserves the status bar height;
        // bottom keeps the last cards above the system navigation bar
        // (edge-to-edge is enforced on Android 15+).
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            // -- Data ------------------------------------------------------
            _sectionTitle(strings.dataSection),
            _card(
              context,
              child: Column(
                children: <Widget>[
                  ListTile(
                    key: const Key('files-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.folder_open_rounded),
                    title: Text(strings.filesTitle),
                    subtitle: Text(
                      strings.filesHint,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const FilesScreen(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // -- Backup & restore (v1.17.0) --------------------------------
            _sectionTitle(strings.backupSectionTitle),
            _card(
              context,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    strings.backupCreateHint,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  ListTile(
                    key: const Key('backup-create-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.backup_outlined),
                    title: Text(strings.backupCreate),
                    onTap: () => _createBackup(context),
                  ),
                  const Divider(height: 1),
                  Text(
                    strings.backupRestoreHint,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  ListTile(
                    key: const Key('backup-restore-tile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.restore_rounded),
                    title: Text(strings.backupRestore),
                    onTap: () => _restoreBackup(context),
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
