import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/opencode_native_runtime.dart';

/// v1.70.2 — the BUILT-IN streaming extractor (bundle install tier 2):
/// pure-Dart gunzip + tar streaming with symlink/hardlink/GNU-longname/
/// PAX support, exercised against REAL tarballs produced by the host's
/// GNU tar in BOTH formats. The OS tar tier is disabled so the runtime
/// must succeed through the streaming path alone.
void main() {
  late Directory tempRoot;
  late Directory prootDir;
  late Directory installDir;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('ocn-stream-');
    prootDir = Directory('${tempRoot.path}/nativelib')
      ..createSync(recursive: true);
    File('${prootDir.path}/libproot.so').writeAsStringSync('ELF');
    File('${prootDir.path}/libproot-loader.so').writeAsStringSync('ELF');
    installDir = Directory('${tempRoot.path}/opencode-native')
      ..createSync(recursive: true);
  });

  tearDown(() {
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });

  /// Builds a fixture tree and packs it twice (GNU + PAX formats):
  /// dirs, exec file, plain file, usrmerge symlink, hardlink, an
  /// ABSOLUTE symlink target, and a >100-char path (L/x headers).
  Map<String, String> buildBundles() {
    final Directory fixture = Directory('${tempRoot.path}/fixture')
      ..createSync(recursive: true);
    final Directory deep = Directory(
      '${fixture.path}/usr/lib/very/deeply/nested/tree/that/keeps/going/on',
    )..createSync(recursive: true);
    File('${deep.path}/${'x' * 90}-payload.bin')
        .writeAsStringSync('deep-content');
    final Directory binDir = Directory('${fixture.path}/usr/bin')
      ..createSync(recursive: true);
    final File tool = File('${binDir.path}/tool.sh')
      ..writeAsStringSync('#!/bin/sh\necho hi\n');
    // exec bit → the extractor must track it in [executables].
    Process.runSync('chmod', <String>['+x', tool.path]);
    File('${binDir.path}/data.bin').writeAsBytesSync(
      List<int>.generate(512 * 3 + 17, (int i) => i % 251),
    ); // >1 block + padding
    Process.runSync('ln', <String>[tool.path, '${binDir.path}/tool2.sh']);
    // usrmerge-style relative symlink + an ABSOLUTE-target symlink.
    Process.runSync('ln', <String>['-s', 'usr/bin', '${fixture.path}/bin']);
    Process.runSync('ln', <String>[
      '-s',
      '/usr/bin/data.bin',
      '${fixture.path}/abs-link.bin',
    ]);
    final String gnu = '${tempRoot.path}/gnu.tgz';
    final String pax = '${tempRoot.path}/pax.tgz';
    assert(
      Process.runSync('tar', <String>[
            '--format=gnu',
            '-czf',
            gnu,
            '-C',
            fixture.path,
            '.',
          ]).exitCode ==
          0,
      'host tar (gnu) is required for this fixture',
    );
    assert(
      Process.runSync('tar', <String>[
            '--format=pax',
            '-czf',
            pax,
            '-C',
            fixture.path,
            '.',
          ]).exitCode ==
          0,
      'host tar (pax) is required for this fixture',
    );
    return <String, String>{'gnu': gnu, 'pax': pax};
  }

  OpenCodeNativeRuntime buildRuntime() => OpenCodeNativeRuntime(
    readNativeInfo: () async =>
        OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
    installDirFactory: () async => installDir,
    passwordGenerator: () => 'fixed-password-123',
    minBundleBytes: 0,
    osTarEnabled: false,
  );

  void expectExtractedTree(String root) {
    final String r = '$root/rootfs';
    // Exec + plain files, content intact (multi-block + odd padding).
    expect(File('$r/usr/bin/tool.sh').readAsStringSync(), contains('echo hi'));
    expect(File('$r/usr/bin/data.bin').lengthSync(), 512 * 3 + 17);
    expect(File('$r/usr/bin/data.bin').readAsBytesSync().first, 0);
    // Hardlink: second name exists with identical content.
    expect(File('$r/usr/bin/tool2.sh').readAsStringSync(), contains('echo hi'));
    // usrmerge symlink stays a LINK with a VERBATIM relative target.
    expect(
      FileSystemEntity.typeSync('$r/bin', followLinks: false),
      FileSystemEntityType.link,
    );
    expect(Link('$r/bin').targetSync(), 'usr/bin');
    // ABSOLUTE symlink target stays verbatim (the guest resolves it).
    expect(
      FileSystemEntity.typeSync('$r/abs-link.bin', followLinks: false),
      FileSystemEntityType.link,
    );
    expect(Link('$r/abs-link.bin').targetSync(), '/usr/bin/data.bin');
    // Long path (GNU 'L' / PAX 'x' path records).
    expect(
      File(
        '$r/usr/lib/very/deeply/nested/tree/that/keeps/going/on/'
        '${'x' * 90}-payload.bin',
      ).readAsStringSync(),
      'deep-content',
    );
    // Marker + password behave like any other install.
    expect(File('$root/installed.marker').existsSync(), isTrue);
  }

  for (final MapEntry<String, String> format in <MapEntry<String, String>>[
    MapEntry<String, String>('gnu', ''),
    MapEntry<String, String>('pax', ''),
  ]) {
    final String name = format.key;
    test('streaming extractor unpacks a REAL $name-format tar.gz', () async {
      final Map<String, String> bundles = buildBundles();
      File('${prootDir.path}/libzagents-rootfs.so')
          .writeAsBytesSync(File(bundles[name]!).readAsBytesSync());

      final OpenCodeNativeRuntime runtime = buildRuntime();
      addTearDown(runtime.dispose);
      await runtime.install();

      expect(runtime.state.phase, OpenCodeNativePhase.stopped);
      expect(runtime.state.message, 'installed');
      expectExtractedTree(installDir.path);
      // The install LOG must narrate the tiers (the v1.70.2 ask).
      expect(runtime.state.logTail, contains('tier 1: system tar disabled'));
      expect(
        runtime.state.logTail,
        contains('tier 2: built-in streaming extractor'),
      );
      expect(runtime.state.logTail, contains('tier 2: extracted OK'));
      expect(runtime.state.logTail, contains('entries unpacked'));
    });
  }

  test(
    'a corrupt bundle fails through the tiers and the LOG names them',
    () async {
      // Valid gzip magic, corrupt body: passes the bundle sanity gate,
      // then BOTH the streaming tier and the in-memory tier must fail
      // and log their reasons.
      final List<int> corrupt = <int>[
        0x1f,
        0x8b,
        0x08,
        0x00,
        ...List<int>.generate(64 * 1024 - 4, (int i) => (i * 7) % 256),
      ];
      File('${prootDir.path}/libzagents-rootfs.so').writeAsBytesSync(corrupt);
      final OpenCodeNativeRuntime runtime = buildRuntime();
      addTearDown(runtime.dispose);
      // A failed extraction does not throw — it lands in the error state
      // with the tier diagnosis in the log (install() returns normally).
      await runtime.install();

      expect(runtime.state.phase, OpenCodeNativePhase.error);
      // Tier 2's failure + tier 3's failure both appear in the log —
      // the copy-error button pastes exactly this diagnosis.
      expect(runtime.state.logTail, contains('tier 2 FAILED'));
      expect(runtime.state.logTail, contains('tier 3 FAILED'));
    },
  );
}
