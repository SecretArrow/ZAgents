import 'dart:async';
import 'dart:io'
    show Directory, File, FileSystemEntityType, FileSystemEntity, IOSink;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/opencode_native_runtime.dart';

/// v1.68.0 OpenCode Native runtime — the embedded Ubuntu-proot machine.
/// Every test drives install → start → stop → uninstall through the
/// injected seams (downloader, launcher, prober, native info, install
/// dir, password): no network, no process, no channel, no path_provider.
///
/// What is pinned here:
///  * the pinned download source (official Ubuntu Base 26.04.1 arm64
///    tarball + its SHA-256 from the release SHA256SUMS);
///  * the install state machine (notInstalled → installing → stopped),
///    the marker file, the generated password + onPasswordCreated;
///  * the proot launch contract: executable path in nativeLibraryDir,
///    `--kill-on-exit`/`--link2symlink`/`-r`/`-b`/`-0` argv, the boot
///    script path, PROOT_LOADER* and OPENCODE_PASSWORD env;
///  * the serve port distinct from the paired-server 4096;
///  * the failure modes (not installed, proot missing, serve never
///    answering) and the busy guard;
///  * ensureReady: the auto-start contract the chat transport relies on.

void main() {
  group('pinned sources', () {
    test('rootfs URL is the official Ubuntu Base 26.04.1 arm64 tarball', () {
      expect(
        OpenCodeNativeRuntime.kRootfsUrl,
        'https://cdimage.ubuntu.com/ubuntu-base/releases/resolute/release/'
        'ubuntu-base-26.04.1-base-arm64.tar.gz',
      );
    });

    test('rootfs SHA-256 is the release digest (arm64 line)', () {
      expect(
        OpenCodeNativeRuntime.kRootfsSha256,
        '5a1906794ced63a71a8119c3f211ef5f0bbe0a243001b4bbd41fdf80c5b219fd',
      );
    });

    test('serve port is 4097 — never the paired-server default 4096', () {
      expect(OpenCodeNativeRuntime.kServePort, 4097);
      expect(OpenCodeNativeRuntime.kServePort, isNot(4096));
    });

    test('bundled rootfs asset is the jniLibs entry release.yml injects', () {
      expect(OpenCodeNativeRuntime.kRootfsBundledAsset, 'libzagents-rootfs.so');
    });
  });

  group('OpenCodeNativeRuntime lifecycle', () {
    late Directory tempRoot;
    late Directory installDir;
    late Directory prootDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('ocn-test-');
      installDir = Directory('${tempRoot.path}/opencode-native');
      prootDir = Directory('${tempRoot.path}/nativelib');
      await prootDir.create(recursive: true);
      // The existence gate: libproot.so must be in nativeLibraryDir.
      await File('${prootDir.path}/libproot.so').writeAsString('ELF');
      await File('${prootDir.path}/libproot-loader.so').writeAsString('ELF');
      await File('${prootDir.path}/libproot-loader-m32.so')
          .writeAsString('ELF');
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    String dirFactoryPath() => '${tempRoot.path}/opencode-native';

    OpenCodeNativeRuntime buildRuntime({
      RootfsTarballDownloader? downloader,
      NativeProcessLauncher? launcher,
      OpenCodeServerProber? prober,
      String Function()? passwordGenerator,
      int readyAfterProbes = 1,
    }) {
      return OpenCodeNativeRuntime(
        readNativeInfo: () async => OpenCodeNativeInfo(
          nativeLibraryDir: prootDir.path,
          dnsServers: const <String>['192.168.1.1'],
        ),
        downloadTarball:
            downloader ??
            _OkDownloader(dirFactoryPath(), readyAfterProbes).call,
        launchProcess: launcher ?? _RecordingLauncher(dirFactoryPath()).launch,
        probeServer: prober ?? _proberReady(readyAfterProbes),
        installDirFactory: () async => installDir,
        passwordGenerator: passwordGenerator ?? () => 'fixed-password-123',
        // Tests install a tiny fake bundle; production's 30 MB truncation
        // floor would reject it (v1.69.6 sanity gate).
        minBundleBytes: 0,
        probeTimeout: const Duration(milliseconds: 400),
        probeInterval: const Duration(milliseconds: 10),
      );
    }

    test(
      'install walks notInstalled → installing → stopped, keeps marker',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        final List<OpenCodeNativeState> states = <OpenCodeNativeState>[];
        final StreamSubscription<OpenCodeNativeState> sub = runtime.states
            .listen(states.add);
        expect(runtime.state.phase, OpenCodeNativePhase.notInstalled);

        await runtime.install();
        // Broadcast delivery is asynchronous — let queued state events
        // reach the listener before asserting on the recorded trail.
        await Future<void>.delayed(const Duration(milliseconds: 15));

        expect(runtime.state.phase, OpenCodeNativePhase.stopped);
        expect(runtime.state.message, 'installed');
        // The emitted trail shows the download (with progress) and the
        // extract step before the final stopped state.
        expect(
          states.map((OpenCodeNativeState s) => s.phase),
          containsAll(const <OpenCodeNativePhase>[
            OpenCodeNativePhase.installing,
            OpenCodeNativePhase.stopped,
          ]),
        );
        final OpenCodeNativeState download = states.firstWhere(
          (OpenCodeNativeState s) => s.message == 'downloading',
        );
        expect(download.progress, isNotNull);
        // Marker + rootfs layout exist, tarball cleaned up.
        expect(
          File('${dirFactoryPath()}/installed.marker').existsSync(),
          isTrue,
        );
        expect(
          File('${dirFactoryPath()}/ubuntu-base.tar.gz').existsSync(),
          isFalse,
        );

        await sub.cancel();
      },
    );

    test(
      'install generates the password once and fires onPasswordCreated',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        String? fired;
        runtime.onPasswordCreated = () => fired = runtime.password;

        await runtime.install();

        expect(fired, 'fixed-password-123');
        expect(
          File('${dirFactoryPath()}/password').readAsStringSync(),
          'fixed-password-123',
        );
        expect(runtime.password, 'fixed-password-123');
      },
    );

    test('install is a no-op when the marker already exists', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await runtime.install();
      int secondDownloads = 0;
      final OpenCodeNativeRuntime second = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
        downloadTarball:
            (
              Uri url,
              String sha,
              IOSink sink,
              void Function(double?) onProgress,
            ) async {
              secondDownloads++;
            },
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'x',
      );
      await second.install();
      expect(secondDownloads, 0);
      expect(second.state.phase, OpenCodeNativePhase.stopped);
      expect(second.state.message, 'already installed');
    });

    test('start before install fails with the installer hint', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await expectLater(
        runtime.start(),
        throwsA(
          isA<OpenCodeNativeException>().having(
            (OpenCodeNativeException e) => e.message,
            'message',
            contains('not installed'),
          ),
        ),
      );
    });

    test(
      'start boots proot with the pinned argv, env and boot script',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        await runtime.install();
        final _RecordingLauncher recorder = _RecordingLauncher(
          dirFactoryPath(),
        );

        final OpenCodeNativeRuntime booted = OpenCodeNativeRuntime(
          readNativeInfo: () async => OpenCodeNativeInfo(
            nativeLibraryDir: prootDir.path,
            dnsServers: const <String>['192.168.1.1', '2001:db8::1'],
          ),
          downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
          launchProcess: recorder.launch,
          probeServer: _proberReady(1),
          installDirFactory: () async => installDir,
          passwordGenerator: () => 'fixed-password-123',
          probeTimeout: const Duration(milliseconds: 400),
          probeInterval: const Duration(milliseconds: 10),
        );

        await booted.start();

        expect(booted.state.phase, OpenCodeNativePhase.running);
        expect(booted.state.message, '127.0.0.1:4097');

        // Executable = libproot.so inside nativeLibraryDir.
        expect(recorder.executable, '${prootDir.path}/libproot.so');
        // The proot root + bindings + the boot script command.
        expect(recorder.arguments, contains('--kill-on-exit'));
        expect(recorder.arguments, contains('--link2symlink'));
        expect(recorder.arguments, contains('${dirFactoryPath()}/rootfs'));
        expect(recorder.arguments, contains('-b'));
        expect(recorder.arguments, contains('/dev'));
        expect(recorder.arguments, contains('/proc'));
        expect(recorder.arguments, contains('/sys'));
        expect(recorder.arguments, contains('-0'));
        final int shIndex = recorder.arguments.indexOf('/bin/sh');
        expect(recorder.arguments.sublist(shIndex), const <String>[
          '/bin/sh',
          '/root/.zagents/boot.sh',
        ]);
        // Loaders + password ride the environment.
        expect(
          recorder.environment['PROOT_LOADER'],
          '${prootDir.path}/libproot-loader.so',
        );
        expect(
          recorder.environment['PROOT_LOADER_32'],
          '${prootDir.path}/libproot-loader-m32.so',
        );
        expect(recorder.environment['OPENCODE_PASSWORD'], 'fixed-password-123');

        // resolv.conf written from the reported DNS servers.
        final String resolv = File('${dirFactoryPath()}/rootfs/etc/resolv.conf')
            .readAsStringSync();
        expect(resolv, contains('nameserver 192.168.1.1'));

        // The idempotent boot script exists and ends by exec-ing serve on
        // the pinned port.
        final String boot = File(
          '${dirFactoryPath()}/rootfs/root/.zagents/boot.sh',
        ).readAsStringSync();
        expect(boot, contains('apt-get'));
        expect(boot, contains('python3'));
        expect(boot, contains('nodejs'));
        expect(boot, contains('https://opencode.ai/install'));
        expect(boot, contains('serve --port 4097'));
        expect(boot, contains('127.0.0.1'));

        await booted.stop();
        expect(recorder.killed, isTrue);
        expect(booted.state.phase, OpenCodeNativePhase.stopped);
      },
    );

    test('start when nativeLibraryDir has no proot fails clearly', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await runtime.install();

      final Directory emptyLib = Directory('${tempRoot.path}/emptylib');
      await emptyLib.create(recursive: true);
      final OpenCodeNativeRuntime broken = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: emptyLib.path),
        downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'p',
      );

      await expectLater(
        broken.start(),
        throwsA(
          isA<OpenCodeNativeException>().having(
            (OpenCodeNativeException e) => e.message,
            'message',
            contains('proot binaries not embedded'),
          ),
        ),
      );
      expect(broken.state.phase, OpenCodeNativePhase.error);
    });

    test(
      'a serve that never answers flips to error and kills the boot',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        await runtime.install();

        final _RecordingLauncher recorder = _RecordingLauncher(
          dirFactoryPath(),
        );
        final OpenCodeNativeRuntime stuck = OpenCodeNativeRuntime(
          readNativeInfo: () async =>
              OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
          downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
          launchProcess: recorder.launch,
          probeServer: (Uri base, String password) async => false,
          installDirFactory: () async => installDir,
          passwordGenerator: () => 'p',
          probeTimeout: const Duration(milliseconds: 60),
          probeInterval: const Duration(milliseconds: 10),
        );

        await expectLater(
          stuck.start(),
          throwsA(isA<OpenCodeNativeException>()),
        );
        expect(stuck.state.phase, OpenCodeNativePhase.error);
        expect(recorder.killed, isTrue);
        expect(recorder.timesLaunched, 1);
      },
    );

    test('busy guard: a second action while installing throws', () async {
      final Completer<void> hold = Completer<void>();
      final OpenCodeNativeRuntime runtime = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
        downloadTarball:
            (
              Uri url,
              String sha,
              IOSink sink,
              void Function(double?) onProgress,
            ) async {
              await hold.future;
              writeFakeTar(sink);
            },
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'p',
      );

      final Future<void> first = runtime.install();
      // Let the install reach the busy section.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await expectLater(
        runtime.install(),
        throwsA(
          isA<OpenCodeNativeException>().having(
            (OpenCodeNativeException e) => e.message,
            'message',
            'busy',
          ),
        ),
      );
      hold.complete();
      await first;
      expect(runtime.state.phase, OpenCodeNativePhase.stopped);
    });

    test('boot log lines update logTail and the status message', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await runtime.install();

      final _PipedLauncher launcher = _PipedLauncher();
      final OpenCodeNativeRuntime chatty = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
        downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
        launchProcess: launcher.launch,
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'p',
        probeTimeout: const Duration(milliseconds: 400),
        probeInterval: const Duration(milliseconds: 10),
      );

      await chatty.start();
      launcher.emit('[zagents-native] apt update ok');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(chatty.state.logTail, contains('apt update ok'));
      expect(chatty.state.message, contains('apt update ok'));
      await chatty.stop();
    });

    test(
      'uninstall wipes the install dir and resets to notInstalled',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        await runtime.install();
        await runtime.start();
        expect(runtime.state.phase, OpenCodeNativePhase.running);

        await runtime.uninstall();

        expect(runtime.state.phase, OpenCodeNativePhase.notInstalled);
        expect(installDir.existsSync(), isFalse);
        expect(runtime.password, isNull);
        expect(
          await runtime.isInstalled,
          isFalse,
          reason: 'uninstall must clear the marker too',
        );
      },
    );

    test('ensureReady on a running runtime is a no-op (no relaunch)', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await runtime.install();
      final _RecordingLauncher recorder = _RecordingLauncher(dirFactoryPath());
      final OpenCodeNativeRuntime booted = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
        downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
        launchProcess: recorder.launch,
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'p',
        probeTimeout: const Duration(milliseconds: 400),
        probeInterval: const Duration(milliseconds: 10),
      );
      await booted.start();
      final int launches = recorder.timesLaunched;
      await booted.ensureReady();
      expect(recorder.timesLaunched, launches);
    });

    test('ensureReady on an installed-but-stopped runtime boots it', () async {
      final OpenCodeNativeRuntime runtime = buildRuntime();
      await runtime.install();
      final _RecordingLauncher recorder = _RecordingLauncher(dirFactoryPath());
      final OpenCodeNativeRuntime lazy = OpenCodeNativeRuntime(
        readNativeInfo: () async =>
            OpenCodeNativeInfo(nativeLibraryDir: prootDir.path),
        downloadTarball: _OkDownloader(dirFactoryPath(), 1).call,
        launchProcess: recorder.launch,
        probeServer: _proberReady(1),
        installDirFactory: () async => installDir,
        passwordGenerator: () => 'p',
        probeTimeout: const Duration(milliseconds: 400),
        probeInterval: const Duration(milliseconds: 10),
      );
      await lazy.ensureReady();
      expect(recorder.timesLaunched, 1);
      expect(lazy.state.phase, OpenCodeNativePhase.running);
    });

    test(
      'ensureReady on a NOT-installed runtime fails with the hint',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime();
        await expectLater(
          runtime.ensureReady(),
          throwsA(
            isA<OpenCodeNativeException>().having(
              (OpenCodeNativeException e) => e.message,
              'message',
              contains('not installed'),
            ),
          ),
        );
      },
    );

    // ---- v1.69.0: the BUNDLED pre-provisioned rootfs -----------------

    test(
      'a bundled rootfs installs OFFLINE — downloader never called',
      () async {
        // The APK carries the pre-provisioned image in nativeLibraryDir.
        await File('${prootDir.path}/libzagents-rootfs.so')
            .writeAsBytes(buildFakeBundledRootfs());
        int downloadCalls = 0;
        final OpenCodeNativeRuntime runtime = buildRuntime(
          downloader:
              (
                Uri url,
                String sha,
                IOSink sink,
                void Function(double?) progress,
              ) async {
                downloadCalls++;
                throw StateError('the bundled install must never download');
              },
        );

        await runtime.install();

        expect(downloadCalls, 0);
        expect(runtime.state.phase, OpenCodeNativePhase.stopped);
        expect(runtime.state.message, 'installed');
        // The provisioned payload survived the unpack (the OS tar path).
        expect(
          File('${dirFactoryPath()}/rootfs/usr/bin/python3').existsSync(),
          isTrue,
        );
        expect(
          File('${dirFactoryPath()}/rootfs/root/.zagents/provisioned')
              .existsSync(),
          isTrue,
          reason: 'the stamp is what makes the first boot skip apt entirely',
        );
        // Marker + password behave like any other install.
        expect(
          File('${dirFactoryPath()}/installed.marker').existsSync(),
          isTrue,
        );
        expect(
          File('${dirFactoryPath()}/password').readAsStringSync(),
          'fixed-password-123',
        );
      },
    );

    test(
      'the bundled usrmerge symlink stays a link (never an empty dir)',
      () async {
        await File('${prootDir.path}/libzagents-rootfs.so')
            .writeAsBytes(buildFakeBundledRootfs());
        final OpenCodeNativeRuntime runtime = buildRuntime();
        await runtime.install();
        expect(
          FileSystemEntity.typeSync(
            '${dirFactoryPath()}/rootfs/bin',
            followLinks: false,
          ),
          FileSystemEntityType.link,
          reason:
              'usrmerge symlinks must survive the unpack — the old '
              'non-file branch made /bin an EMPTY DIRECTORY (no /bin/sh)',
        );
      },
    );

    test('first message auto-installs from the bundle, then boots', () async {
      await File('${prootDir.path}/libzagents-rootfs.so')
          .writeAsBytes(buildFakeBundledRootfs());
      final _RecordingLauncher recorder = _RecordingLauncher(dirFactoryPath());
      final OpenCodeNativeRuntime runtime = buildRuntime(
        launcher: recorder.launch,
      );

      // NOT installed — the bundle makes ensureReady self-serve.
      await runtime.ensureReady();

      expect(recorder.timesLaunched, 1);
      expect(runtime.state.phase, OpenCodeNativePhase.running);
      expect(File('${dirFactoryPath()}/installed.marker').existsSync(), isTrue);
    });

    test(
      'the download-path extractor creates symlinks as links (v1.69.0 fix)',
      () async {
        final OpenCodeNativeRuntime runtime = buildRuntime(
          downloader:
              (
                Uri url,
                String sha,
                IOSink sink,
                void Function(double?) progress,
              ) async {
                writeFakeTarWithSymlink(sink);
              },
        );
        await runtime.install();
        expect(
          FileSystemEntity.typeSync(
            '${dirFactoryPath()}/rootfs/bin',
            followLinks: false,
          ),
          FileSystemEntityType.link,
        );
        expect(
          File('${dirFactoryPath()}/rootfs/usr/bin/sh').existsSync(),
          isTrue,
        );
        expect(runtime.state.message, 'installed');
      },
    );
  });
}

/// Writes a REAL gzip tarball through the sink: extraction runs on real
/// bytes, and the one entry carries the exec bit so the restore-list
/// path collects at least one path.
void writeFakeTar(IOSink sink) {
  final Archive archive = Archive();
  final ArchiveFile sh = ArchiveFile(
    'bin/sh',
    4,
    Uint8List.fromList(<int>[1, 2, 3, 4]),
  );
  sh.mode = 0x1ED; // rwxr-xr-x — exec bits present
  archive.add(sh);
  final List<int> tar = TarEncoder().encode(archive);
  sink.add(GZipEncoder().encode(tar));
}

/// A download-path tarball that carries a usrmerge-style symlink: the
/// in-memory extractor must create it as a LINK, not an empty directory.
void writeFakeTarWithSymlink(IOSink sink) {
  final Archive archive = Archive();
  final ArchiveFile sh = ArchiveFile(
    'usr/bin/sh',
    4,
    Uint8List.fromList(<int>[1, 2, 3, 4]),
  )..mode = 0x1ED;
  archive.add(sh);
  archive.add(ArchiveFile.symlink('bin', 'usr/bin'));
  sink.add(GZipEncoder().encode(TarEncoder().encode(archive)));
}

/// The fake PRE-PROVISIONED bundle: the payload (python3) + the
/// provisioning stamp the boot script skips on + the usrmerge `bin`
/// symlink — the essentials a real build_rootfs.sh bundle carries.
Uint8List buildFakeBundledRootfs() {
  final Archive archive = Archive();
  final ArchiveFile py = ArchiveFile(
    'usr/bin/python3',
    2,
    Uint8List.fromList(<int>[1, 2]),
  )..mode = 0x1ED;
  archive.add(py);
  final ArchiveFile stamp = ArchiveFile(
    'root/.zagents/provisioned',
    0,
    Uint8List(0),
  )..mode = 0x1A4;
  archive.add(stamp);
  archive.add(ArchiveFile.symlink('bin', 'usr/bin'));
  return Uint8List.fromList(GZipEncoder().encode(TarEncoder().encode(archive)));
}

/// A downloader that "downloads" instantly: writes a valid fake tar to
/// the sink (so the extract path runs on real files) and reports
/// progress. The SHA verification is the seam's own contract — fakes
/// bypass it by design.
class _OkDownloader {
  _OkDownloader(this.installPath, this.readyAfter);

  final String installPath;
  final int readyAfter;

  Future<void> call(
    Uri url,
    String expectedSha256,
    IOSink sink,
    void Function(double?) onProgress,
  ) async {
    expect(url.toString(), OpenCodeNativeRuntime.kRootfsUrl);
    expect(expectedSha256, OpenCodeNativeRuntime.kRootfsSha256);
    onProgress(0.5);
    writeFakeTar(sink);
    onProgress(1);
  }
}

OpenCodeServerProber _proberReady(int callsBeforeTrue) {
  int calls = 0;
  return (Uri base, String password) async {
    calls++;
    expect(base.toString(), 'http://127.0.0.1:4097');
    return calls >= callsBeforeTrue;
  };
}

/// Records one launch and stays alive until killed.
class _RecordingLauncher {
  _RecordingLauncher(this.installPath);

  final String installPath;
  late String executable;
  late List<String> arguments;
  late Map<String, String> environment;
  bool killed = false;
  int timesLaunched = 0;
  final Completer<int> _exit = Completer<int>();

  Future<NativeProcessHandle> launch(
    String exe,
    List<String> args,
    Map<String, String> env,
  ) async {
    executable = exe;
    arguments = List<String>.from(args);
    environment = Map<String, String>.from(env);
    timesLaunched++;
    return NativeProcessHandle(
      exitCode: _exit.future,
      kill: () async {
        killed = true;
        if (!_exit.isCompleted) _exit.complete(0);
        return true;
      },
      out: const Stream<List<int>>.empty(),
    );
  }
}

/// A launcher whose output stream the test can push lines into.
class _PipedLauncher {
  final StreamController<List<int>> _out =
      StreamController<List<int>>.broadcast();
  final Completer<int> _exit = Completer<int>();

  void emit(String line) {
    _out.add('$line\n'.codeUnits);
  }

  Future<NativeProcessHandle> launch(
    String exe,
    List<String> args,
    Map<String, String> env,
  ) async {
    return NativeProcessHandle(
      exitCode: _exit.future,
      kill: () async {
        if (!_exit.isCompleted) _exit.complete(0);
        return true;
      },
      out: _out.stream,
    );
  }
}
