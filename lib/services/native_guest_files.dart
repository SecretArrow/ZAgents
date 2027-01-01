// ignore_for_file: prefer_initializing_formals
import 'dart:io';

import 'file_system_service.dart';
import 'opencode_native_runtime.dart';

/// v1.71.0 — read-only browsing + copy-out bridge over the OpenCode
/// Native guest machine.
///
/// The whole Ubuntu proot tree is plain app-storage files on the host
/// (`<documents>/opencode-native/rootfs` — see
/// [OpenCodeNativeRuntime.rootfsDir]), so the app can list/read/copy
/// guest files DIRECTLY, even while the serve process is stopped. This
/// service is the host side of that bridge:
///
/// * [list] — dotfile-filtered, symlink-safe listing of one guest
///   folder (the same discipline as [FileSystemService.list], so the
///   usrmerge links (`bin` → `usr/bin`) never loop);
/// * [copyToChat] — copies a guest file into a chat's own sandbox
///   (`<sandbox>/ubuntu/<relpath>`), which is what makes an AI-created
///   file appear in the Files tab with every existing action (share,
///   zip, export) working unchanged.
///
/// Read-only by design: the guest is a machine (700 MB, apt state,
/// opencode install) — the app must not be able to delete or rename
/// inside it from the file manager UI.
class NativeGuestFiles {
  // A private named parameter would make the constructor uncallable
  // from di.dart — the same private-field shape as the runtime seam in
  // opencode_native_client.dart.
  NativeGuestFiles({required OpenCodeNativeRuntime runtime})
    : _runtime = runtime;

  final OpenCodeNativeRuntime _runtime;

  /// The guest's canonical AI-output folder (the boot script creates it
  /// and the native agent's prompt convention says files for the user
  /// land there).
  static const String kDefaultRoot = 'root/zagents';

  static const List<String> kQuickRoots = <String>['root/zagents', 'root', ''];

  Future<Directory?> _root() async {
    if (!await _runtime.isInstalled) return null;
    final Directory dir = await _runtime.rootfsDir;
    return dir.existsSync() ? dir : null;
  }

  /// Lists one guest folder. [guestRelativePath] is a guest path
  /// WITHOUT the leading slash (e.g. `root/zagents`, empty = guest `/`).
  /// Returns null when the machine is not installed.
  Future<List<FsEntry>?> list(String guestRelativePath) async {
    final Directory? root = await _root();
    if (root == null) return null;
    final String safe = _sanitize(guestRelativePath);
    final Directory dir = Directory(
      '${root.path}${safe.isEmpty ? '' : '/$safe'}',
    );
    if (!dir.existsSync()) return const <FsEntry>[];
    final List<FsEntry> out = <FsEntry>[];
    for (final FileSystemEntity entity in dir.listSync(followLinks: false)) {
      final String name = entity.path.split(Platform.pathSeparator).last;
      if (name.isEmpty || name.startsWith('.')) continue;
      try {
        final FileStat stat = entity.statSync();
        out.add(
          FsEntry(
            name: name,
            relativePath: safe.isEmpty ? name : '$safe/$name',
            isDirectory: stat.type == FileSystemEntityType.directory,
            sizeBytes: stat.type == FileSystemEntityType.directory
                ? 0
                : stat.size,
            modified: stat.modified,
          ),
        );
      } catch (_) {
        // A file the guest is writing right now — skip, never crash.
      }
    }
    out.sort(
      (FsEntry a, FsEntry b) => a.isDirectory == b.isDirectory
          ? a.name.toLowerCase().compareTo(b.name.toLowerCase())
          : (a.isDirectory ? -1 : 1),
    );
    return out;
  }

  /// Resolves a guest-relative path to its HOST file (or null).
  Future<File?> hostFileFor(String guestRelativePath) async {
    final Directory? root = await _root();
    if (root == null) return null;
    final File file = File('${root.path}/${_sanitize(guestRelativePath)}');
    return file.existsSync() ? file : null;
  }

  /// Reads a guest text file (preview). Null when unavailable.
  Future<String?> readText(String guestRelativePath) async {
    final File? file = await hostFileFor(guestRelativePath);
    if (file == null) return null;
    try {
      // Cap previews at 256 KB — a text preview, not a log viewer.
      final RandomAccessFile handle = await file.open();
      try {
        final int length = await handle.length();
        final Uint8ListView view = await handle.read(
          length > 262144 ? 262144 : length,
        );
        return String.fromCharCodes(view);
      } finally {
        await handle.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// Copies a guest file into the ACTIVE chat's sandbox under
  /// `ubuntu/<guestRelativePath>` (parents created). Returns the
  /// sandbox-relative destination, or null on failure.
  Future<String?> copyToChat(
    String guestRelativePath,
    Directory sandboxRoot,
  ) async {
    final File? source = await hostFileFor(guestRelativePath);
    if (source == null) return null;
    final String safe = _sanitize(guestRelativePath);
    try {
      final File dest = File('${sandboxRoot.path}/ubuntu/$safe');
      final Directory parent = dest.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await source.copy(dest.path);
      return 'ubuntu/$safe';
    } catch (_) {
      return null;
    }
  }

  /// Strips traversal: guest paths are host-confined by construction
  /// (they resolve under the rootfs), but stay strict anyway.
  static String _sanitize(String guestRelativePath) {
    final List<String> segments = guestRelativePath
        .split('/')
        .where((String s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    return segments.join('/');
  }
}

// dart:io's RandomAccessFile.read returns Uint8List; alias keeps the
// readText code above independent of that exact type name.
typedef Uint8ListView = List<int>;
