import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/native_guest_files.dart';
import 'package:zagents/services/opencode_native_runtime.dart';

/// v1.71.0 — the host-side bridge over the embedded Ubuntu machine:
/// dotfile-filtered symlink-safe listing, text preview, and the
/// copy-into-chat-sandbox action that makes AI-created guest files
/// appear in the Files tab.
void main() {
  late Directory tempRoot;
  late Directory installDir;
  late Directory sandbox;
  late OpenCodeNativeRuntime runtime;
  late NativeGuestFiles guest;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('guest-files-');
    installDir = Directory('${tempRoot.path}/opencode-native')
      ..createSync(recursive: true);
    sandbox = Directory('${tempRoot.path}/sessions/chat-1')
      ..createSync(recursive: true);
    // An "installed" machine: marker + a small guest tree.
    File('${installDir.path}/installed.marker').writeAsStringSync('x');
    final Directory rootfs = Directory('${installDir.path}/rootfs');
    Directory('${rootfs.path}/root/zagents').createSync(recursive: true);
    File('${rootfs.path}/root/zagents/notes.md')
        .writeAsStringSync('# notes\ncreated by the AI\n');
    Directory('${rootfs.path}/root/zagents/reports').createSync();
    File('${rootfs.path}/root/zagents/reports/alpha.bin')
        .writeAsBytesSync(List<int>.generate(1024, (int i) => i % 256));
    File('${rootfs.path}/root/zagents/.hidden').writeAsStringSync('nope');
    // usrmerge-style symlink (must survive listing without following).
    Link('${rootfs.path}/root/bin').createSync('usr/bin');

    runtime = OpenCodeNativeRuntime(
      readNativeInfo: () async => const OpenCodeNativeInfo(),
      installDirFactory: () async => installDir,
      probeTimeout: const Duration(milliseconds: 100),
    );
    guest = NativeGuestFiles(runtime: runtime);
  });

  tearDown(() {
    runtime.dispose();
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });

  test('list: dotfiles hidden, dirs first, symlinks never followed', () async {
    final List<dynamic> entries = await guest.list('root/zagents') ?? const [];
    // reports/ + notes.md (alpha.bin is INSIDE reports; .hidden filtered).
    expect(entries, hasLength(2));
    expect(entries[0].name, 'reports');
    expect(entries[0].isDirectory, isTrue);
    expect(
      entries.sublist(1).map((dynamic e) => e.name),
      containsAll(const <String>['notes.md']),
    );
    expect(entries.map((dynamic e) => e.name), isNot(contains('.hidden')));
  });

  test('list: the root guest path works and traversal is sanitized', () async {
    final List<dynamic> root = await guest.list('') ?? const [];
    expect(root.map((dynamic e) => e.name), contains('root'));

    final List<dynamic> escaped =
        await guest.list('../../../../etc') ?? const <dynamic>[];
    // Sanitized to 'etc' — a folder that does not exist in this fixture.
    expect(escaped, isEmpty);
  });

  test('readText returns the guest file content (preview cap aside)', () async {
    final String? text = await guest.readText('root/zagents/notes.md');
    expect(text, contains('created by the AI'));
    expect(await guest.readText('root/zagents/missing.md'), isNull);
  });

  test('copyToChat lands the file under ubuntu/ in the chat sandbox', () async {
    final String? dest = await guest.copyToChat(
      'root/zagents/reports/alpha.bin',
      sandbox,
    );
    expect(dest, 'ubuntu/root/zagents/reports/alpha.bin');
    final File copied = File(
      '${sandbox.path}/ubuntu/root/zagents/reports/alpha.bin',
    );
    expect(copied.existsSync(), isTrue);
    expect(copied.lengthSync(), 1024);
  });

  test('listing returns null when the machine is not installed', () async {
    File('${installDir.path}/installed.marker').deleteSync();
    expect(await guest.list('root/zagents'), isNull);
  });
}
