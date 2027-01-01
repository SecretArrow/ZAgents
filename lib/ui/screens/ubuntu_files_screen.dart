import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../di.dart';
import '../../l10n/app_strings.dart';
import '../../services/file_system_service.dart';
import '../../services/native_guest_files.dart';
import '../theme.dart';
import '../widgets/app_message.dart';
import '../widgets/paged_list.dart';

/// v1.71.0 — the Ubuntu file manager: a read-only browser over the
/// embedded machine's filesystem (OpenCode Native's proot root, which
/// is plain app storage on the host — browsable even while the serve
/// process is stopped).
///
/// * Quick-jump chips: the AI output folder (`/root/zagents`), the
///   guest home (`/root`) and the full machine (`/`).
/// * Open: folder navigation + text preview for files.
/// * Per-file actions: Share (any file) and **Copy to this chat** —
///   which pulls the file into the ACTIVE chat's Files workspace
///   (under `ubuntu/<path>`), where rename/zip/export all work.
///
/// Read-only by design: the guest is a whole machine; the app must not
/// delete or rename inside it.
class UbuntuFilesScreen extends ConsumerStatefulWidget {
  const UbuntuFilesScreen({super.key});

  @override
  ConsumerState<UbuntuFilesScreen> createState() => _UbuntuFilesScreenState();
}

class _UbuntuFilesScreenState extends ConsumerState<UbuntuFilesScreen> {
  String _current = NativeGuestFiles.kDefaultRoot;
  List<FsEntry> _entries = const <FsEntry>[];
  bool _loading = true;
  bool _installed = true;

  NativeGuestFiles get _guest => ref.read(nativeGuestFilesProvider);

  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final List<FsEntry>? entries = await _guest.list(_current);
    if (!mounted) return;
    setState(() {
      _installed = entries != null;
      _entries = entries ?? const <FsEntry>[];
      _loading = false;
      _generation++;
    });
  }

  void _appMessage(String message) {
    if (!mounted) return;
    showAppMessage(context, message);
  }

  void _jumpTo(String guestRelativePath) {
    setState(() => _current = guestRelativePath);
    _refresh();
  }

  Future<bool> _goUp() async {
    if (_current.isEmpty) {
      return true; // let the route pop — already at the machine root
    }
    final int cut = _current.lastIndexOf('/');
    setState(() => _current = cut < 0 ? '' : _current.substring(0, cut));
    await _refresh();
    return false; // handled: stay in the browser
  }

  Future<void> _openEntry(FsEntry entry) async {
    if (entry.isDirectory) {
      setState(() => _current = entry.relativePath);
      await _refresh();
      return;
    }
    await _preview(entry);
  }

  Future<void> _preview(FsEntry entry) async {
    final AppStrings strings = stringsOf(context);
    final String? text = await _guest.readText(entry.relativePath);
    if (!mounted) return;
    if (text == null) {
      _appMessage(strings.ubuntuFilesPreviewFailed);
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        builder: (BuildContext _, ScrollController scroll) => ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: <Widget>[
            Text(
              entry.name,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              text,
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _share(FsEntry entry) async {
    final File? host = await _guest.hostFileFor(entry.relativePath);
    if (host == null) return;
    try {
      await SharePlus.instance.share(
        ShareParams(files: <XFile>[XFile(host.path)]),
      );
    } catch (_) {
      if (mounted) _appMessage(stringsOf(context).operationFailed);
    }
  }

  /// The bridge action: pull the guest file into the ACTIVE chat's own
  /// Files workspace (`ubuntu/<guest path>`), where every existing
  /// Files action (rename, zip, export, share) then applies.
  Future<void> _copyToChat(FsEntry entry) async {
    final AppStrings strings = stringsOf(context);
    final String? sessionId = ref.read(activeSessionIdProvider);
    if (sessionId == null) {
      _appMessage(strings.filesNoChatTitle);
      return;
    }
    final Directory sandboxRoot = await ref
        .read(sessionSandboxProvider)
        .rootFor(sessionId);
    final String? copied = await _guest.copyToChat(
      entry.relativePath,
      sandboxRoot,
    );
    if (!mounted) return;
    _appMessage(
      copied == null
          ? strings.ubuntuFilesCopyFailed
          : strings.ubuntuFilesCopied,
    );
  }

  String _sizeLabel(FsEntry entry) {
    if (entry.isDirectory) return '—';
    final int kb = entry.sizeBytes ~/ 1024;
    if (kb < 1) return '${entry.sizeBytes} B';
    if (kb < 1024) return '$kb KB';
    return '${(kb / 1024).toStringAsFixed(1)} MB';
  }

  IconData _iconFor(FsEntry entry) {
    if (entry.isDirectory) return Icons.folder_rounded;
    switch (entry.extension) {
      case 'md':
      case 'txt':
        return Icons.description_outlined;
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'webp':
      case 'gif':
        return Icons.image_outlined;
      case 'json':
      case 'yaml':
      case 'yml':
      case 'toml':
        return Icons.data_object_outlined;
      case 'sh':
        return Icons.terminal_rounded;
      case 'zip':
      case 'gz':
      case 'xz':
        return Icons.folder_zip_outlined;
      case 'py':
        return Icons.code_rounded;
      case 'js':
        return Icons.javascript_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = stringsOf(context);
    final ZPalette palette = context.palette;
    final String pathLabel = _current.isEmpty ? '/' : '/$_current';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) async {
        if (didPop) return;
        final bool pop = await _goUp();
        if (pop && mounted) {
          Navigator.of(this.context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(strings.ubuntuFilesTitle),
          actions: <Widget>[
            IconButton(
              key: const Key('ubuntu-files-refresh'),
              tooltip: strings.ubuntuFilesTitle,
              onPressed: _refresh,
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: <Widget>[
                      _chip(
                        key: const Key('ubuntu-files-quick-ai'),
                        label: strings.ubuntuFilesRootAI,
                        path: NativeGuestFiles.kDefaultRoot,
                      ),
                      const SizedBox(width: 8),
                      _chip(
                        key: const Key('ubuntu-files-quick-home'),
                        label: strings.ubuntuFilesRootHome,
                        path: 'root',
                      ),
                      const SizedBox(width: 8),
                      _chip(
                        key: const Key('ubuntu-files-quick-all'),
                        label: strings.ubuntuFilesRootAll,
                        path: '',
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  pathLabel,
                  key: const Key('ubuntu-files-path'),
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: palette.muted,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: Text(
                  strings.ubuntuFilesReadOnlyHint,
                  style: TextStyle(fontSize: 11, color: palette.muted),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : !_installed
                    ? _notInstalled(strings)
                    : RefreshIndicator(
                        onRefresh: _refresh,
                        child: _entries.isEmpty
                            ? ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                children: <Widget>[
                                  const SizedBox(height: 96),
                                  Icon(
                                    Icons.folder_open_rounded,
                                    size: 56,
                                    color: palette.muted,
                                  ),
                                  const SizedBox(height: 12),
                                  Center(child: Text(strings.ubuntuFilesEmpty)),
                                ],
                              )
                            : PagedList<FsEntry>(
                                key: ValueKey<int>(_generation),
                                items: _entries,
                                searchFieldKey: const Key(
                                  'ubuntu-files-search-field',
                                ),
                                itemBuilder: (
                                  BuildContext ctx,
                                  FsEntry entry,
                                ) => _tile(entry, ctx.palette),
                              ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _notInstalled(AppStrings strings) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(Icons.dns_rounded, size: 56),
          const SizedBox(height: 12),
          Text(
            strings.ubuntuFilesNotInstalled,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13),
          ),
        ],
      ),
    ),
  );

  Widget _chip({
    required Key key,
    required String label,
    required String path,
  }) => ActionChip(
    key: key,
    label: Text(label),
    onPressed: () => _jumpTo(path),
    backgroundColor: _current == path
        ? Theme.of(context).colorScheme.primaryContainer
        : null,
  );

  Widget _tile(FsEntry entry, ZPalette palette) => ListTile(
    key: Key('ubuntu-file-${entry.name}'),
    leading: Icon(_iconFor(entry), size: 24),
    title: Text(
      entry.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 14),
    ),
    subtitle: Text(
      '${entry.isDirectory ? 'dir' : _sizeLabel(entry)} · '
              '${entry.modified.toLocal()}'
          .split('.')
          .first,
      style: TextStyle(fontSize: 11, color: palette.muted),
    ),
    onTap: () => _openEntry(entry),
    trailing: PopupMenuButton<String>(
      key: Key('ubuntu-file-menu-${entry.name}'),
      icon: const Icon(Icons.more_vert_rounded, size: 20),
      onSelected: (String action) {
        if (action == 'share') {
          _share(entry);
        } else if (action == 'copy') {
          _copyToChat(entry);
        } else if (action == 'open') {
          _openEntry(entry);
        }
      },
      itemBuilder: (BuildContext _) => <PopupMenuEntry<String>>[
        if (!entry.isDirectory)
          PopupMenuItem<String>(
            value: 'open',
            child: Text(stringsOf(context).open),
          ),
        if (!entry.isDirectory) ...<PopupMenuEntry<String>>[
          PopupMenuItem<String>(
            value: 'share',
            child: Text(stringsOf(context).share),
          ),
          PopupMenuItem<String>(
            value: 'copy',
            child: Text(stringsOf(context).ubuntuFilesCopyToChat),
          ),
        ],
      ],
    ),
  );
}
