/// OpenCode Native — the EMBEDDED opencode environment (v1.68.0).
///
/// One class owns the whole life of a self-contained "AI provider with a
/// real Linux machine behind it": an Ubuntu 26.04 (arm64) userland kept
/// inside the app's own storage and executed through proot — the same
/// ptrace-based, NO-ROOT technique Termux/proot-distro proved on stock
/// Android. Inside that root the runtime provisions python3, nodejs and
/// the opencode CLI, then boots `opencode serve` on 127.0.0.1:4097 so the
/// EXISTING OpenCodeServeClient transport (chat, tasks, VM tools, live
/// browser shell) speaks to a server that physically lives inside the app.
///
/// ## Anatomy
///
/// * **proot + loaders ship inside the APK** as `libproot.so`,
///   `libproot-loader.so`, `libproot-loader-m32.so` (release.yml drops
///   them into `jniLibs/arm64-v8a/`, and the `useLegacyPackaging` guard
///   extracts them to `nativeLibraryDir` with the execute bit — the
///   Android 10+ W^X rule forbids exec() of app-data files, so the
///   binaries MUST ride in the APK's lib dir, exactly like
///   `libllamaserver.so`).
/// * **v1.69.0: the Ubuntu rootfs is BUNDLED too.** release.yml builds
///   a qemu-provisioned image (python3 + nodejs + npm + the opencode CLI
///   installed at BUILD time inside the rootfs, apt caches cleaned, the
///   provisioning stamp written) and ships it as
///   `libzagents-rootfs.so` in the APK's lib dir. Installing OpenCode
///   Native is now a pure OFFLINE unpack of that bundle: no download,
///   no apt, no opencode.ai fetch at first start — the boot script
///   finds the provisioning stamp and goes straight to serve. The
///   historical download flow (official Ubuntu Base tarball, pinned by
///   SHA-256) remains as the fallback for APKs built without the
///   bundle (forks, dev builds), and its first boot still provisions
///   over the network.
/// * **Every later boot is instant**: the idempotent marker file
///   (`/root/.zagents/provisioned`) skips provisioning and goes straight
///   to serve.
///
/// ## Testability
///
/// Every platform touch is an injectable seam: [downloadTarball],
/// [launchProcess], [probeServer], [readNativeInfo], [passwordGenerator]
/// and the install root [installDirFactory]. Unit tests (see
/// `test/unit/opencode_native_runtime_test.dart`) drive install → start →
/// stop → uninstall entirely with fakes — no network, no process, no
/// channel.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show
        Directory,
        File,
        FileSystemEntity,
        FileSystemEntityType,
        HttpStatus,
        IOSink,
        Link,
        Platform,
        Process,
        ProcessException,
        ProcessResult,
        RandomAccessFile,
        gzip;
import 'dart:math';

import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Failure of an OpenCode Native action — always user-descriptive, never
/// a raw transport error.
class OpenCodeNativeException implements Exception {
  const OpenCodeNativeException(this.message);

  final String message;

  @override
  String toString() => 'OpenCodeNativeException: $message';
}

/// Lifecycle phases of the embedded runtime. Ordered from "nothing on
/// disk" to "server answering".
enum OpenCodeNativePhase {
  /// No rootfs on disk yet. The only meaningful action is [OpenCodeNativeRuntime.install].
  notInstalled,

  /// install() in progress (download / verify / extract).
  installing,

  /// Rootfs present, server not running.
  stopped,

  /// start() in progress (proot boot, provisioning or serve wait).
  starting,

  /// `opencode serve` is answering on the loopback port.
  running,

  /// The last install/start attempt failed; [OpenCodeNativeState.message]
  /// carries the cause.
  error,
}

/// One snapshot of the runtime, broadcast on every transition.
class OpenCodeNativeState {
  const OpenCodeNativeState({
    this.phase = OpenCodeNativePhase.notInstalled,
    this.progress,
    this.message = '',
    this.logTail = '',
  });

  final OpenCodeNativePhase phase;

  /// 0.0–1.0 while phase is `installing` (download/extract), null
  /// otherwise.
  final double? progress;

  /// Human-readable status DETAIL for the Settings tile (the UI
  /// localizes the phase itself; this carries "42%" or the failing
  /// command's tail).
  final String message;

  /// Last ~40 lines of the boot script output — the only real evidence
  /// of what apt/opencode are doing during a slow first start.
  final String logTail;

  bool get isRunning => phase == OpenCodeNativePhase.running;
}

/// Native-side facts the runtime needs: where the APK extracted the
/// proot binaries, and which DNS servers Android is currently using
/// (written into the guest's /etc/resolv.conf — proot shares the host
/// network but NOT the host resolver config).
class OpenCodeNativeInfo {
  const OpenCodeNativeInfo({
    this.nativeLibraryDir,
    this.dnsServers = const <String>[],
    this.isArm64 = true,
  });

  final String? nativeLibraryDir;
  final List<String> dnsServers;

  /// v1.69.6 — whether this device can run the arm64 rootfs at all.
  /// Defaults to true so non-Android hosts (tests, desktop) never gate.
  final bool isArm64;
}

/// Handle to a launched long-lived process. Production wraps
/// `dart:io` Process; tests fake exit + kill.
class NativeProcessHandle {
  NativeProcessHandle({
    required this.exitCode,
    required this.kill,
    this.out = const Stream<List<int>>.empty(),
  });

  final Future<int> exitCode;
  final Future<bool> Function() kill;

  /// Merged stdout+stderr tap.
  final Stream<List<int>> out;
}

/// Native-info seam — production reads the `zagents/native`
/// MethodChannel (MainActivity.kt); tests inject a constant.
typedef OpenCodeNativeInfoReader = Future<OpenCodeNativeInfo> Function();

/// Process-spawn seam.
typedef NativeProcessLauncher = Future<NativeProcessHandle> Function(
  String executable,
  List<String> arguments,
  Map<String, String> environment,
);

/// Readiness probe seam: returns true once the server answers.
typedef OpenCodeServerProber = Future<bool> Function(
  Uri baseUrl,
  String password,
);

/// Tarball fetcher seam — streams bytes into [sink], verifies the SHA-256
/// (throwing on mismatch) and reports progress (null = size unknown).
typedef RootfsTarballDownloader = Future<void> Function(
  Uri url,
  String expectedSha256,
  IOSink sink,
  void Function(double?) onProgress,
);

/// Install-dir seam — production: `<documents>/opencode-native`.
typedef InstallDirFactory = Future<Directory> Function();

/// Free-space seam — production asks the `zagents/native` channel for
/// StatFs numbers; tests inject a constant. Null = unknown (skip gate).
typedef FreeSpaceReader = Future<int?> Function(String path);

/// The runtime itself. ONE instance lives for the whole app life (see
/// di.dart); every public action is serialized through [_inFlight] so a
/// Settings double-tap can never run two installs at once.
class OpenCodeNativeRuntime {
  OpenCodeNativeRuntime({
    OpenCodeNativeInfoReader? readNativeInfo,
    NativeProcessLauncher? launchProcess,
    OpenCodeServerProber? probeServer,
    RootfsTarballDownloader? downloadTarball,
    InstallDirFactory? installDirFactory,
    String Function()? passwordGenerator,
    FreeSpaceReader? readFreeBytes,
    int? minBundleBytes,
    Future<int?> Function(String path)? dirSizeReader,
    bool? osTarEnabled,
    http.Client? httpClient,
    Duration? probeTimeout,
    Duration? probeInterval,
  }) {
    _readNativeInfo = readNativeInfo ?? _channelNativeInfoReader;
    _launchProcess = launchProcess ?? _dartIoProcessLauncher;
    _probeServer = probeServer ?? _httpProbeServer;
    // The default downloader is an INSTANCE method (it reads the injected
    // http client), so this one seam is bound in the body, not the
    // initializer list.
    _downloadTarball = downloadTarball ?? _streamingTarballDownloader;
    _installDirFactory = installDirFactory ?? _documentsInstallDir;
    _passwordGenerator = passwordGenerator ?? _randomPassword;
    _readFreeBytes = readFreeBytes ?? _channelFreeSpaceReader;
    _minBundleBytes = minBundleBytes ?? _defaultMinBundleBytes;
    _dirSizeReader = dirSizeReader ?? _duDirSizeKb;
    _osTarEnabled = osTarEnabled ?? true;
    _injectedHttpClient = httpClient;
    _probeTimeout = probeTimeout ?? _defaultProbeTimeout;
    _probeInterval = probeInterval ?? _defaultProbeInterval;
  }

  // ------------------------------------------------------------------
  // Pinned, verified sources of the embedded environment.
  // ------------------------------------------------------------------

  /// Official Ubuntu Base 26.04.1 LTS (Resolute Raccoon) arm64 rootfs —
  /// https://cdimage.ubuntu.com/ubuntu-base/releases/resolute/release/
  static const String kRootfsUrl =
      'https://cdimage.ubuntu.com/ubuntu-base/releases/resolute/release/'
      'ubuntu-base-26.04.1-base-arm64.tar.gz';

  /// SHA-256 of that tarball, from the release's own SHA256SUMS file.
  static const String kRootfsSha256 =
      '5a1906794ced63a71a8119c3f211ef5f0bbe0a243001b4bbd41fdf80c5b219fd';

  /// The loopback port `opencode serve` binds INSIDE the proot root.
  /// Deliberately different from the paired-server default 4096 so an
  /// external OpenCode Serve and the embedded one can coexist.
  static const int kServePort = 4097;

  /// APK-carried binaries (extracted to nativeLibraryDir by the legacy
  /// packaging guard): the proot executable and its two loaders.
  static const String kProotBinary = 'libproot.so';
  static const String kProotLoader = 'libproot-loader.so';
  static const String kProotLoader32 = 'libproot-loader-m32.so';

  /// APK-carried PRE-PROVISIONED rootfs (v1.69.0): a gzip tar of an
  /// Ubuntu 26.04 arm64 userland whose python3/nodejs/npm/opencode
  /// install happened at BUILD time (scripts/build_rootfs.sh under
  /// qemu), cached + shipped by release.yml as this jniLibs entry.
  /// Present → [install] unpacks it and NEVER touches the network.
  static const String kRootfsBundledAsset = 'libzagents-rootfs.so';

  /// First boot legitimately takes minutes (apt + opencode download);
  /// later boots answer within seconds. Both timings are injectable so
  /// unit tests drive the wait loop in milliseconds.
  static const Duration _defaultProbeTimeout = Duration(minutes: 8);
  static const Duration _defaultProbeInterval = Duration(seconds: 2);
  static const int _logTailLines = 40;
  static const int _chmodChunk = 250;

  /// v1.69.6 — sanity floor for the bundled image: the real bundle is
  /// ~270 MB, so anything smaller is a truncated payload, not a rootfs.
  /// Injectable so tests can install their tiny fake bundles.
  static const int _defaultMinBundleBytes = 30 * 1024 * 1024;

  /// v1.69.6 — the in-memory tier-3 decoder is for small tarballs only
  /// (tests, tiny fallbacks); the real image would be materialized
  /// several times over in the Dart heap and OOM-kill the app.
  static const int _inMemoryExtractLimit = 64 * 1024 * 1024;

  /// v1.69.6 — free-space floors: the bundled image unpacks to ~700 MB
  /// and the tier-2 fallback transiently writes a second plain tar, so
  /// 1.5 GB covers the worst case; the download path needs ~1 GB.
  static const int _bundleSpaceFloor = 1536 * 1024 * 1024;
  static const int _downloadSpaceFloor = 1024 * 1024 * 1024;

  late final OpenCodeNativeInfoReader _readNativeInfo;
  late final NativeProcessLauncher _launchProcess;
  late final OpenCodeServerProber _probeServer;
  late final RootfsTarballDownloader _downloadTarball;
  late final InstallDirFactory _installDirFactory;
  late final String Function() _passwordGenerator;
  late final FreeSpaceReader _readFreeBytes;
  late final int _minBundleBytes;
  late final Future<int?> Function(String path) _dirSizeReader;

  /// v1.70.2 — tests (and the LIVE harness) can disable the OS tar tier
  /// to exercise the built-in streaming extractor against real bundles.
  late final bool _osTarEnabled;
  late final http.Client? _injectedHttpClient;
  late final Duration _probeTimeout;
  late final Duration _probeInterval;

  final StreamController<OpenCodeNativeState> _stateController =
      StreamController<OpenCodeNativeState>.broadcast();

  OpenCodeNativeState _state = const OpenCodeNativeState();
  NativeProcessHandle? _process;

  /// The operation currently executing (install/start/stop/uninstall).
  /// Sharing the future itself — instead of watching the state stream —
  /// is what lets [ensureReady] wait out an in-flight install: the old
  /// stream-tail hung forever when that install ended in `stopped`.
  Future<void>? _inFlight;
  String? _password;
  bool _exitedEarly = false;

  /// Live state stream for the Settings UI and the auto-start wrapper.
  Stream<OpenCodeNativeState> get states => _stateController.stream;
  OpenCodeNativeState get state => _state;
  String? get password => _password;

  /// Fired after a fresh serve password is generated — di.dart wires it
  /// into the OpenCode Native provider preset's apiKey so the entire
  /// existing OpenCodeServeClient stack (chat, tasks, VM, model picker)
  /// works with zero changes.
  VoidCallback? onPasswordCreated;

  /// True while an install/start/stop/uninstall is executing — the
  /// Settings buttons disable on this, not only on the emitted phase
  /// (the pre-emit window of install() is otherwise tappable).
  bool get isBusy => _inFlight != null;

  /// Serializes actions; every public verb goes through this guard.
  /// Staying `async` matters: a sync `throw` would escape `expectLater`
  /// and every caller that treats the returned Future as the failure
  /// channel.
  Future<void> _guarded(Future<void> Function() body) async {
    if (_inFlight != null) throw const OpenCodeNativeException('busy');
    final Future<void> run = Future<void>(() async {
      try {
        await body();
      } finally {
        _inFlight = null;
      }
    });
    _inFlight = run;
    return run;
  }

  void _emit(
    OpenCodeNativePhase phase, {
    String message = '',
    double? progress,
    String? logTail,
  }) {
    _state = OpenCodeNativeState(
      phase: phase,
      progress: progress,
      message: message,
      logTail: logTail ?? _state.logTail,
    );
    if (!_stateController.isClosed) {
      _stateController.add(_state);
    }
  }

  // ------------------------------------------------------------------
  // Filesystem layout
  // ------------------------------------------------------------------

  Future<Directory> get _installRoot => _installDirFactory();

  /// v1.71.0 — PUBLIC: the guest machine's root ON THE HOST. The whole
  /// Ubuntu proot tree is plain app-storage files, so the app can
  /// browse/copy them directly (the Ubuntu file manager + the Files
  /// bridge). Null-safe: returns the dir regardless of install state;
  /// callers gate on [isInstalled].
  Future<Directory> get rootfsDir => _rootfsDir;

  Future<Directory> get _rootfsDir async {
    final Directory root = await _installRoot;
    return Directory('${root.path}/rootfs');
  }

  Future<File> get _markerFile async {
    final Directory root = await _installRoot;
    return File('${root.path}/installed.marker');
  }

  Future<File> get _passwordFile async {
    final Directory root = await _installRoot;
    return File('${root.path}/password');
  }

  /// Installed = marker file present (rootfs extraction finished and
  /// provisioning can happen lazily at first boot).
  Future<bool> get isInstalled async => (await _markerFile).exists();

  // ------------------------------------------------------------------
  // install()
  // ------------------------------------------------------------------

  /// Downloads, verifies and extracts the Ubuntu Base rootfs, then
  /// generates the serve password. Re-running on an installed runtime
  /// is a no-op success.
  ///
  /// v1.69.0 — the bundled pre-provisioned rootfs wins when the APK
  /// carries it: the install is a pure offline unpack (see
  /// [kRootfsBundledAsset]); the download flow below is the fallback
  /// for builds without the bundle.
  Future<void> install() => _guarded(() async {
    if (await isInstalled) {
      _emit(OpenCodeNativePhase.stopped, message: 'already installed');
      return;
    }
    final Directory root = await _installRoot;
    if (!await root.exists()) await root.create(recursive: true);

    try {
      // v1.69.6 — gate BEFORE any work: the bundled machine is arm64-only,
      // and on a v7a/x86_64 install the old flow downloaded 33 MB just to
      // fail at start() with a generic "proot not embedded" error.
      final OpenCodeNativeInfo info = await _readNativeInfo();
      if (!info.isArm64) {
        _emit(
          OpenCodeNativePhase.error,
          message:
              'OpenCode Native needs an arm64-v8a device — this device '
              'cannot run the bundled Ubuntu machine',
        );
        throw const OpenCodeNativeException(
          'OpenCode Native requires Android arm64 (arm64-v8a)',
        );
      }

      final Directory rootfs = await _rootfsDir;
      await _resetDir(rootfs);

      final File? bundled = await _bundledRootfsFile();
      await _ensureFreeSpace(
        root.path,
        bundled != null ? _bundleSpaceFloor : _downloadSpaceFloor,
      );

      final bool ok = bundled != null
          ? await _installFromBundle(bundled, rootfs)
          : await _installFromDownload(root, rootfs);
      if (!ok) {
        // No marker is written; drop the partial tree so the next attempt
        // never inherits a half-unpacked rootfs.
        try {
          await _resetDir(rootfs);
        } catch (_) {
          // best effort
        }
        return; // the failing step already emitted the error state
      }
    } catch (e) {
      // An unexpected throw (ProcessException from tar, a corrupt bundle
      // detected by the sanity checks...) must land in `error` — the old
      // code left the phase stuck in `installing` with only Uninstall
      // offered by the Settings card.
      if (_state.phase != OpenCodeNativePhase.error) {
        _emit(OpenCodeNativePhase.error, message: 'install failed: $e');
      }
      rethrow;
    }

    await (await _markerFile).writeAsString(
      DateTime.now().toIso8601String(),
      flush: true,
    );

    // Generate + persist the serve password exactly once.
    await _loadPassword();

    _emit(OpenCodeNativePhase.stopped, message: 'installed');
  });

  /// The bundled rootfs tarball inside this APK's native library dir,
  /// or null when the build did not carry it (forks, dev builds — the
  /// download fallback owns the install then).
  Future<File?> _bundledRootfsFile() async {
    final OpenCodeNativeInfo info = await _readNativeInfo();
    final String? libDir = info.nativeLibraryDir;
    if (libDir == null || libDir.isEmpty) return null;
    final File bundled = File('$libDir/$kRootfsBundledAsset');
    if (!await bundled.exists()) return null;

    // v1.69.6 — sanity BEFORE the unpack: a truncated or non-gzip bundle
    // (poisoned CI cache, partial install) must fail here with a clear
    // message instead of cascading into the OOM-prone fallback tiers.
    final int length = await bundled.length();
    if (length < _minBundleBytes) {
      throw OpenCodeNativeException(
        'bundled rootfs is truncated ($length bytes) — reinstall the APK',
      );
    }
    final RandomAccessFile handle = await bundled.open();
    try {
      final Uint8List magic = await handle.read(2);
      const int gzipMagic0 = 0x1f;
      const int gzipMagic1 = 0x8b;
      if (magic.length < 2 ||
          magic[0] != gzipMagic0 ||
          magic[1] != gzipMagic1) {
        throw OpenCodeNativeException(
          'bundled rootfs is not a gzip archive — reinstall the APK',
        );
      }
    } finally {
      await handle.close();
    }
    return bundled;
  }

  /// Unpacks the pre-provisioned bundle. Tier 1 is the OS tar (fast,
  /// preserves modes/symlinks/hardlinks natively); tier 2 is the
  /// BUILT-IN streaming extractor — pure Dart, zero external tools,
  /// zero extra disk (v1.70.2: it replaced the old gzip+plain-tar tier
  /// whose 700 MB second copy ENOSPC-failed on tight devices and whose
  /// dependence on toybox gzip broke on ROMs without it — the combined
  /// failure cascaded into the tier-3 refusal users saw as "cannot
  /// unpack the bundled rootfs"). Tier 3 stays for small tarballs.
  /// Every attempt is logged into the state's logTail so Settings (and
  /// the copy-error button) shows exactly WHAT failed and WHY.
  Future<bool> _installFromBundle(File bundled, Directory rootfs) async {
    _emit(
      OpenCodeNativePhase.installing,
      message: 'extracting bundled rootfs',
      logTail: 'bundled rootfs: ${bundled.lengthSync()} bytes\n',
    );
    final List<String> executables = <String>[];
    final List<String> log = <String>[];
    void logLine(String line) {
      log.add(line);
      // Keep a sane tail (same budget as the boot log).
      if (log.length > _logTailLines * 2) {
        log.removeRange(0, log.length - _logTailLines * 2);
      }
      _emit(
        OpenCodeNativePhase.installing,
        message: 'extracting bundled rootfs',
        logTail: '${log.join('\n')}\n',
      );
    }

    final Timer? progress = _startExtractionProgress(bundled, rootfs);
    try {
      // Tier 1: OS tar one-shot (the fast path on every modern platform).
      if (_osTarEnabled) {
        logLine('tier 1: system tar -xzf');
        try {
          await _resetDir(rootfs);
          await _extractTarballOs(bundled, rootfs, gzip: true);
          logLine('tier 1: extracted OK');
          return true;
        } catch (e) {
          logLine('tier 1 FAILED: $e');
        }
      } else {
        logLine('tier 1: system tar disabled (diagnostic mode)');
      }
      // Tier 2: the built-in streaming extractor — works on every
      // Android (no toybox gzip needed) and writes no second copy of
      // the image, so the peak disk need is the unpacked tree alone.
      logLine('tier 2: built-in streaming extractor');
      try {
        await _resetDir(rootfs);
        await _extractTarStream(
          bundled.openRead().transform(gzip.decoder),
          rootfs,
          executables,
          logLine,
        );
        logLine('tier 2: extracted OK (${executables.length} executables)');
        await _restoreExecBits(rootfs, executables);
        return true;
      } catch (e) {
        logLine('tier 2 FAILED: $e');
      }
      // Tier 3: in-memory pure Dart (small tarballs only — tests, tiny
      // fallbacks); the real image would OOM-kill the app.
      final int bundleBytes = await bundled.length();
      if (bundleBytes > _inMemoryExtractLimit) {
        logLine(
          'tier 3 refused: bundle is $bundleBytes bytes (in-memory '
          'decoding would exhaust RAM)',
        );
        _emit(
          OpenCodeNativePhase.error,
          message:
              'extract failed: every extraction method failed — '
              'open the log and copy the error for a report',
          logTail: '${log.join('\n')}\n',
        );
        return false;
      }
      logLine('tier 3: in-memory decoder');
      try {
        await _resetDir(rootfs);
        await _extractTarball(bundled, rootfs, executables);
        logLine('tier 3: extracted OK');
      } catch (e) {
        logLine('tier 3 FAILED: $e');
        _emit(
          OpenCodeNativePhase.error,
          message: 'extract failed: $e',
          logTail: '${log.join('\n')}\n',
        );
        return false;
      }
      await _restoreExecBits(rootfs, executables);
      return true;
    } finally {
      progress?.cancel();
    }
  }

  /// The historical install source: downloads the pinned Ubuntu Base
  /// tarball, verifies its SHA-256 and extracts it in memory. Kept for
  /// APKs built without the bundled rootfs.
  Future<bool> _installFromDownload(Directory root, Directory rootfs) async {
    _emit(OpenCodeNativePhase.installing, message: 'downloading', progress: 0);
    final File tarball = File('${root.path}/ubuntu-base.tar.gz');
    try {
      final IOSink sink = tarball.openWrite();
      try {
        await _downloadTarball(
          Uri.parse(kRootfsUrl),
          kRootfsSha256,
          sink,
          (double? p) => _emit(
            OpenCodeNativePhase.installing,
            message: 'downloading',
            progress: p,
          ),
        );
      } catch (e) {
        await sink.close().catchError((Object _) {});
        _emit(OpenCodeNativePhase.error, message: 'download failed: $e');
        return false;
      }
      await sink.flush();
      await sink.close();

      _emit(OpenCodeNativePhase.installing, message: 'extracting');
      final List<String> executables = <String>[];
      try {
        await _extractTarball(tarball, rootfs, executables);
      } catch (e) {
        _emit(OpenCodeNativePhase.error, message: 'extract failed: $e');
        return false;
      }
      await _restoreExecBits(rootfs, executables);
      return true;
    } finally {
      // v1.69.6 — the tarball dies on EVERY exit path (the old code kept
      // ~33 MB of untrusted bytes forever after a SHA-256 mismatch).
      await tarball.delete().catchError((Object _) => File(''));
    }
  }

  /// OS-level tar extraction. [gzip] selects `-xzf` (compressed) or
  /// `-xf` (plain); both preserve symlinks and file modes, which the
  /// in-memory decoder path must (and now does) emulate.
  Future<void> _extractTarballOs(
    File tarball,
    Directory target, {
    required bool gzip,
  }) async {
    // Prefer the absolute toybox path: an OEM that trims PATH for app
    // processes would otherwise turn both tiers into silent no-ops.
    ProcessResult? result;
    for (final String bin in <String>['/system/bin/tar', 'tar']) {
      try {
        result = await Process.run(bin, <String>[
          gzip ? '-xzf' : '-xf',
          tarball.path,
          '-C',
          target.path,
        ]);
        break;
      } on ProcessException {
        continue;
      }
    }
    if (result == null || result.exitCode != 0) {
      throw OpenCodeNativeException(
        'tar exited ${result?.exitCode}: ${result?.stderr}',
      );
    }
  }

  /// Streams a gunzipped tar into [target] — pure Dart, O(1) memory,
  /// no external tools, no intermediate copy. Handles regular files,
  /// directories, symlinks, HARDLINKS (ln, copy fallback), GNU long
  /// names (L/K), and PAX path/linkpath overrides (x headers); every
  /// other metadata entry is skipped. Entry names are passed through
  /// the same [_safeEntryName] traversal guard as the in-memory path.
  Future<void> _extractTarStream(
    Stream<List<int>> gunzipped,
    Directory target,
    List<String> executables,
    void Function(String) log,
  ) async {
    final _ChunkReader reader = _ChunkReader(gunzipped);
    String pendingLongName = '';
    String pendingLongLink = '';
    int entries = 0;
    while (true) {
      final Uint8List? header = await reader.take(512);
      if (header == null) break; // stream ended
      if (_isZeroBlock(header)) break; // end-of-archive marker
      final String rawName = _tarString(header, 0, 100);
      final int mode = _tarOctal(header, 100);
      final int size = _tarOctal(header, 124);
      final int type = header[156];
      final String linkname = _tarString(header, 157, 100);
      final String prefix = _tarString(header, 345, 155);

      // Metadata entries carry the NEXT entry's name/link.
      if (type == 0x4C) {
        // 'L' GNU long name
        pendingLongName = await _tarPayloadString(reader, size);
        continue;
      }
      if (type == 0x4B) {
        // 'K' GNU long link
        pendingLongLink = await _tarPayloadString(reader, size);
        continue;
      }
      if (type == 0x78 || type == 0x67) {
        // 'x'/'g' PAX headers — parse path/linkpath records, skip rest.
        final String pax = await _tarPayloadString(reader, size);
        for (final Match m in RegExp(
          r'(?:^|\n)(\d+) (path|linkpath)=([^\n]*)',
        ).allMatches(pax)) {
          final String value = m.group(3)!;
          if (m.group(2) == 'path') {
            pendingLongName = value;
          } else {
            pendingLongLink = value;
          }
        }
        continue;
      }

      String name = pendingLongName.isNotEmpty
          ? pendingLongName
          : (prefix.isEmpty ? rawName : '$prefix/$rawName');
      final String link = pendingLongLink.isNotEmpty
          ? pendingLongLink
          : linkname;
      pendingLongName = '';
      pendingLongLink = '';

      final String safeName = _safeEntryName(name);
      if (safeName.isEmpty) {
        await reader.skip(_tarPad(size));
        continue;
      }
      final String path = '${target.path}/$safeName';
      entries++;

      if (type == 0x35) {
        // '5' directory
        final Directory dir = Directory(path);
        if (!await dir.exists()) await dir.create(recursive: true);
        await reader.skip(_tarPad(size));
      } else if (type == 0x32) {
        // '2' symlink — created AS A LINK (usrmerge depends on it). The
        // target string stays VERBATIM: it is resolved by the GUEST at
        // runtime (proot maps guest-absolute paths into the root), so
        // rewriting it here would break absolute links.
        if (link.isEmpty) {
          await reader.skip(_tarPad(size));
          continue;
        }
        final Link lnk = Link(path);
        final FileSystemEntityType type0 = FileSystemEntity.typeSync(path);
        if (type0 == FileSystemEntityType.notFound) {
          await File(path).parent.create(recursive: true);
          try {
            await lnk.create(link, recursive: false);
          } catch (_) {
            // A filesystem without symlink support: degrade to a copy
            // of the target when it exists inside the tree.
            log('symlink unsupported at $safeName — copied instead');
            final String stripped = link.startsWith('/')
                ? link.substring(1)
                : link;
            await _copyIfExists(
              '${target.path}/${_safeEntryName(stripped)}',
              path,
            );
          }
        }
        await reader.skip(_tarPad(size));
      } else if (type == 0x31) {
        // '1' hardlink — same inode, second name. dart:io has no
        // link(), so /system/bin/ln (toybox baseline on every Android)
        // with a copy fallback: a copy behaves identically for the
        // multi-call binaries this image uses them for (argv[0] split).
        await reader.skip(_tarPad(size));
        final String? resolved = _resolveHardlinkTarget(link, target, safeName);
        if (resolved == null) {
          log('hardlink $safeName -> $link: target missing, skipped');
          continue;
        }
        final Directory parent = File(path).parent;
        if (!await parent.exists()) await parent.create(recursive: true);
        bool linked = false;
        for (final String bin in <String>['/system/bin/ln', 'ln']) {
          try {
            final ProcessResult r = await Process.run(bin, <String>[
              resolved,
              path,
            ]);
            if (r.exitCode == 0) {
              linked = true;
              break;
            }
          } catch (_) {
            // try next
          }
        }
        if (!linked) {
          await _copyIfExists(resolved, path);
          log('hardlink $safeName: ln unavailable — copied');
        }
      } else if (type == 0x30 || type == 0x00) {
        // '0'/NUL regular file — stream the payload out in chunks.
        final File file = File(path);
        final Directory parent = file.parent;
        if (!await parent.exists()) await parent.create(recursive: true);
        final IOSink sink = file.openWrite();
        int remaining = size;
        try {
          while (remaining > 0) {
            final int want = remaining > 262144 ? 262144 : remaining;
            final Uint8List? chunk = await reader.take(want);
            if (chunk == null) {
              throw const OpenCodeNativeException('bundle truncated mid-file');
            }
            sink.add(chunk);
            remaining -= want;
          }
          await sink.flush();
          await sink.close();
        } catch (e) {
          // v1.70.2 — write errors (ENOSPC on a full device above all)
          // must fail the tier LOUDLY: a swallowed close() error used to
          // turn a half-written tree into a silent "extracted OK".
          await sink.close().catchError((Object _) {});
          throw OpenCodeNativeException('write failed at $safeName: $e');
        }
        await reader.skip(_tarPad(size));
        // 0x49 == 0o111: exec bits in the tar mode.
        if ((mode & 0x49) != 0) executables.add(path);
      } else {
        // Any other type (char/block devices are never in this image,
        // but stay safe): skip the payload.
        await reader.skip(size + _tarPad(size));
      }
    }
    log('streaming extractor: $entries entries unpacked');
  }

  /// Reads a tar metadata payload (L/K/x) as text + trailing padding.
  Future<String> _tarPayloadString(_ChunkReader reader, int size) async {
    if (size <= 0) return '';
    final Uint8List? data = await reader.take(size);
    if (data == null) {
      throw const OpenCodeNativeException('bundle truncated in metadata');
    }
    await reader.skip(_tarPad(size));
    // NUL-terminated string.
    int end = data.length - 1;
    while (end >= 0 && data[end] == 0) {
      end--;
    }
    return utf8.decode(data.sublist(0, end + 1), allowMalformed: true);
  }

  static int _tarPad(int size) => (512 - (size % 512)) % 512;

  static bool _isZeroBlock(Uint8List block) {
    for (int i = 0; i < block.length; i++) {
      if (block[i] != 0) return false;
    }
    return true;
  }

  static String _tarString(Uint8List block, int offset, int length) {
    int end = offset;
    final int stop = offset + length;
    while (end < stop && block[end] != 0) {
      end++;
    }
    return utf8.decode(block.sublist(offset, end), allowMalformed: true);
  }

  /// Little-endian-in-octal: tar numbers are NUL/space padded octal.
  static int _tarOctal(Uint8List block, int offset) {
    int value = 0;
    for (int i = offset; i < offset + 12; i++) {
      final int b = block[i];
      if (b == 0 || b == 0x20) break; // NUL or space terminator
      if (b < 0x30 || b > 0x37) continue; // tolerate sparse/gnu base-256
      value = value * 8 + (b - 0x30);
    }
    return value;
  }

  /// Hardlink targets are archive-rooted (sometimes with a './' prefix,
  /// sometimes relative to the entry's own directory — the archive 4.x
  /// decoder normalizes the latter). Try both, best-effort.
  String? _resolveHardlinkTarget(
    String link,
    Directory target,
    String entryName,
  ) {
    final String safe = _safeEntryName(link);
    if (safe.isEmpty) return null;
    final List<String> candidates = <String>[
      '${target.path}/$safe',
      '${target.path}/${_safeEntryName('${File(entryName).parent.path}/$safe')}',
    ];
    for (final String c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  Future<void> _copyIfExists(String src, String dst) async {
    final File source = File(src);
    if (!await source.exists()) return;
    final File dstFile = File(dst);
    final Directory parent = dstFile.parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    await source.copy(dstFile.path);
  }

  /// Extracts the gzip tar into [target], refusing path escapes
  /// (`../`, absolute entries) — the tarball is remote content. Every
  /// entry whose tar mode carries an exec bit lands in [executables] so
  /// [_restoreExecBits] can re-mark it afterwards (dart:io has no chmod).
  ///
  /// v1.69.0 — symbolic-link entries are created AS LINKS. This matters
  /// more than it looks: the Ubuntu Base rootfs carries usrmerge
  /// symlinks (`/bin` → `usr/bin`, `/lib64` → `usr/lib64`...), and the
  /// old "every non-file entry is a directory" branch turned each of
  /// them into an EMPTY DIRECTORY — a guest with no `/bin/sh`. The OS
  /// tar tiers (the bundled-rootfs fast path) were always correct.
  Future<void> _extractTarball(
    File tarball,
    Directory target,
    List<String> executables,
  ) async {
    final Uint8List bytes = await tarball.readAsBytes();
    final Archive archive = TarDecoder().decodeBytes(
      GZipDecoder().decodeBytes(bytes),
    );
    for (final ArchiveFile entry in archive) {
      final String safeName = _safeEntryName(entry.name);
      if (safeName.isEmpty) continue;
      final String path = '${target.path}/$safeName';
      // NOTE: `isSymbolicLink` MUST be tested before `isFile` — in
      // archive 4.x a symlink entry's `isFile` field is still true
      // (TarDecoder maps typeflag '2' onto ArchiveFile.stream), so the
      // flag is the only reliable discriminator.
      if (entry.isSymbolicLink) {
        final String targetName = entry.symbolicLink ?? '';
        if (targetName.isEmpty) continue;
        await File(path).parent.create(recursive: true);
        final Link link = Link(path);
        final FileSystemEntityType type = FileSystemEntity.typeSync(path);
        if (type == FileSystemEntityType.notFound) {
          await link.create(targetName, recursive: false);
        }
      } else if (entry.isFile) {
        final File file = File(path);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.content as List<int>, flush: false);
        // 0x49 == 0o111: user/group/other exec bits. Dart has no octal
        // literals, so the tar mode's executable bits are tested in hex.
        if ((entry.mode & 0x49) != 0) executables.add(path);
      } else {
        final Directory dir = Directory(path);
        if (!await dir.exists()) await dir.create(recursive: true);
      }
    }
  }

  /// Normalizes one archive entry name: strips leading `./` / `/`,
  /// refuses `..` traversal, keeps inner paths intact.
  String _safeEntryName(String raw) {
    String name = raw;
    while (name.startsWith('./') || name.startsWith('/')) {
      name = name.startsWith('./') ? name.substring(2) : name.substring(1);
    }
    if (name.isEmpty || name == '.') return '';
    final List<String> segments = name
        .split('/')
        .where((String s) => s.isNotEmpty)
        .toList();
    if (segments.contains('..')) return '';
    return segments.join('/');
  }

  /// Best-effort `chmod a+x` over the extracted executables (chunked,
  /// /system/bin/chmod only on Android). proot's loader mmaps guest
  /// ELF files without going through the kernel's execve, so serving
  /// works even when a chunk fails — but apt/dpkg postinst scripts
  /// `test -x` their helpers, so the bits matter.
  Future<void> _restoreExecBits(Directory rootfs, List<String> paths) async {
    if (!Platform.isAndroid || paths.isEmpty) return;
    for (int i = 0; i < paths.length; i += _chmodChunk) {
      final List<String> slice = paths.skip(i).take(_chmodChunk).toList();
      try {
        await Process.run('/system/bin/chmod', <String>['a+x', ...slice]);
      } catch (_) {
        try {
          await Process.run('chmod', <String>['a+x', ...slice]);
        } catch (_) {
          // Non-fatal: the loader path tolerates missing bits.
        }
      }
    }
  }

  // ------------------------------------------------------------------
  // start()
  // ------------------------------------------------------------------

  /// Boots proot and waits for `opencode serve` to answer on the
  /// loopback port. Idempotent: a running server returns immediately.
  Future<void> start() => _guarded(() async {
    try {
      await _startInternal();
    } catch (e) {
      // v1.69.6 — a launch failure (ProcessException: exec format, missing
      // loader, permission) must land in `error`; the old code left the
      // phase stuck in `starting` with only Uninstall offered by Settings.
      if (_state.phase != OpenCodeNativePhase.error) {
        _emit(OpenCodeNativePhase.error, message: 'start failed: $e');
      }
      rethrow;
    }
  });

  Future<void> _startInternal() async {
    if (_state.isRunning) return;
    if (!await isInstalled) {
      throw const OpenCodeNativeException(
        'OpenCode Native is not installed — open Settings to install it',
      );
    }
    final String pw = await _loadPassword();

    final OpenCodeNativeInfo info = await _readNativeInfo();
    final String? prootDir = info.nativeLibraryDir;
    if (prootDir == null || prootDir.isEmpty) {
      _emit(
        OpenCodeNativePhase.error,
        message: 'nativeLibraryDir unavailable on this platform',
      );
      throw const OpenCodeNativeException(
        'proot runtime not found — OpenCode Native needs Android arm64',
      );
    }
    final String proot = '$prootDir/$kProotBinary';
    if (!await File(proot).exists()) {
      _emit(
        OpenCodeNativePhase.error,
        message:
            'libproot.so missing from nativeLibraryDir — the APK '
            'build did not embed the proot binaries',
      );
      throw const OpenCodeNativeException('proot binaries not embedded');
    }

    final Directory rootfs = await _rootfsDir;
    final Directory installRoot = await _installRoot;
    // A fresh boot must not inherit the previous attempt's log tail.
    _emit(OpenCodeNativePhase.starting, message: 'booting proot', logTail: '');

    // resolv.conf: proot shares the host NETWORK but the guest resolver
    // reads the guest file — write the DNS servers Android reported
    // (public fallbacks keep apt working when the channel stays silent).
    final List<String> dns = info.dnsServers
        .where((String s) => s.trim().isNotEmpty)
        .toList();
    final String resolv = dns.isEmpty
        ? 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n'
        : dns.map((String s) => 'nameserver $s\n').join();
    final File resolvFile = File('${rootfs.path}/etc/resolv.conf');
    await resolvFile.parent.create(recursive: true);
    await resolvFile.writeAsString(resolv, flush: true);

    await _writeBootScript(rootfs);

    final Map<String, String> env = <String, String>{
      'HOME': '/root',
      'TERM': 'xterm-256color',
      'PATH': '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
      'LANG': 'C.UTF-8',
      'DEBIAN_FRONTEND': 'noninteractive',
      'PROOT_LOADER': '$prootDir/$kProotLoader',
      'PROOT_LOADER_32': '$prootDir/$kProotLoader32',
      'PROOT_TMP_DIR': installRoot.path,
      // v1.71.0 — the Android app env leaks into the guest (Dart merges
      // the parent environment); with the host TMPDIR the guest used to
      // materialize the whole '/data/user/0/<pkg>/cache/...' tree INSIDE
      // the rootfs when tools honored TMPDIR. Pin the guest's own tmp.
      'TMPDIR': '/tmp',
      'OPENCODE_PASSWORD': pw,
    };

    _exitedEarly = false;
    // A previous proot may have died without --kill-on-exit firing (a
    // SIGKILLed proot auto-detaches its tracees); its orphaned
    // `opencode serve` keeps the port and makes this boot look ready
    // while answering from a dead tree. Sweep leftovers first.
    await _killOrphanGuests();
    final NativeProcessHandle process = await _launchProcess(proot, <String>[
      '--kill-on-exit',
      '--link2symlink',
      '-r',
      rootfs.path,
      '-b',
      '/dev',
      '-b',
      '/proc',
      '-b',
      '/sys',
      '-0',
      '/bin/sh',
      '/root/.zagents/boot.sh',
    ], env);
    _process = process;
    _monitor(process);

    _emit(OpenCodeNativePhase.starting, message: 'waiting for serve');
    final bool ready = await _waitUntilReady(pw);
    if (!ready) {
      await _stopInternal(emitState: false);
      _emit(
        OpenCodeNativePhase.error,
        message: _exitedEarly
            ? 'the proot/serve process exited before answering '
                  '(see log)'
            : 'opencode serve did not answer in time',
      );
      throw const OpenCodeNativeException(
        'opencode serve did not become ready',
      );
    }
    _emit(OpenCodeNativePhase.running, message: '127.0.0.1:$kServePort');
  }

  /// Idempotent boot script: provision once, then exec serve.
  Future<void> _writeBootScript(Directory rootfs) async {
    final Directory scriptDir = Directory('${rootfs.path}/root/.zagents');
    if (!await scriptDir.exists()) await scriptDir.create(recursive: true);
    final File script = File('${scriptDir.path}/boot.sh');
    await script.writeAsString(_bootScript(kServePort), flush: true);
  }

  /// The guest-side first-boot + serve script. `[ -x … ] || [ -f … ]`
  /// tolerates a partial chmod pass — proot's loader mmaps ELF files
  /// without the kernel's execve, so a missing bit must not block boot.
  static String _bootScript(int port) =>
      '''
#!/bin/sh
# Generated by ZAgents OpenCodeNativeRuntime (v1.68.0).
set -u
LOG() { echo "[zagents-native] \$*"; }

mkdir -p /root/zagents /root/.zagents

# ---------- one-time provisioning --------------------------------
if [ ! -f /root/.zagents/provisioned ]; then
  LOG "first boot: apt update (can take a few minutes)"
  apt-get update -y || LOG "apt-get update FAILED - continuing"

  LOG "installing python3 nodejs npm curl ca-certificates git"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \\
    python3 python3-pip nodejs npm curl ca-certificates git || \\
    LOG "apt-get install FAILED - continuing"

  LOG "installing opencode CLI (official installer)"
  curl -fsSL https://opencode.ai/install | bash || \\
    LOG "opencode installer failed, trying npm"

  have_opencode() {
    for c in /root/.opencode/bin/opencode /usr/local/bin/opencode \\
             /usr/bin/opencode; do
      if [ -x "\$c" ] || [ -f "\$c" ]; then return 0; fi
    done
    return 1
  }

  if ! have_opencode; then
    LOG "npm fallback: opencode-ai"
    npm install -g opencode-ai@latest || LOG "npm install failed too"
  fi

  touch /root/.zagents/provisioned
  LOG "provisioning done"
fi

# ---------- locate the CLI and exec serve ------------------------
OC=""
for c in /root/.opencode/bin/opencode /usr/local/bin/opencode \\
         /usr/bin/opencode; do
  if [ -x "\$c" ] || [ -f "\$c" ]; then OC="\$c"; break; fi
done
if [ -z "\$OC" ]; then
  LOG "FATAL: opencode CLI not found after provisioning"
  exit 1
fi

LOG "starting opencode serve on 127.0.0.1:$port"
exec "\$OC" serve --port $port --hostname 127.0.0.1
''';

  /// Loads the persisted serve password, generating one when the file
  /// is missing/empty (and firing [onPasswordCreated] so the provider
  /// preset learns it).
  Future<String> _loadPassword() async {
    final File file = await _passwordFile;
    if (await file.exists()) {
      final String raw = (await file.readAsString()).trim();
      if (raw.isNotEmpty) {
        _password = raw;
        return raw;
      }
    }
    final String pw = _passwordGenerator();
    await file.writeAsString(pw, flush: true);
    _password = pw;
    onPasswordCreated?.call();
    return pw;
  }

  /// Keeps [OpenCodeNativeState.logTail] fresh and flips the phase to
  /// error when the process dies before/while serving.
  void _monitor(NativeProcessHandle process) {
    final List<String> lines = <String>[];
    process.out.listen(
      (List<int> data) {
        // v1.69.6 — a stale monitor (from a failed boot that was replaced
        // by a newer start()) must not poison the new boot's logs/state.
        if (!identical(_process, process)) return;
        lines.addAll(utf8.decode(data, allowMalformed: true).split('\n'));
        if (lines.length > _logTailLines) {
          lines.removeRange(0, lines.length - _logTailLines);
        }
        // The newest NON-EMPTY line becomes the status detail — a chunk
        // ending in '\n' would otherwise make lines.last an empty
        // string and blank the message.
        String lastLine = '';
        for (final String line in lines.reversed) {
          if (line.trim().isNotEmpty) {
            lastLine = line;
            break;
          }
        }
        _emit(
          _state.phase,
          logTail: lines.join('\n'),
          message: lastLine.isEmpty ? _state.message : lastLine,
        );
      },
      onError: (Object _) {},
      cancelOnError: false,
    );
    unawaited(
      process.exitCode.then((int code) {
        // Superseded by a newer boot, or stopped deliberately: stay silent.
        if (!identical(_process, process)) return;
        if (_state.phase == OpenCodeNativePhase.starting) {
          _exitedEarly = true;
        } else if (_state.phase == OpenCodeNativePhase.running) {
          _emit(
            OpenCodeNativePhase.error,
            message: 'serve process exited (code $code)',
          );
        }
      }),
    );
  }

  /// Polls the loopback /api/info endpoint until serve answers, bounded
  /// by the injectable probe timeout and by the boot process staying
  /// alive.
  Future<bool> _waitUntilReady(String password) async {
    final Uri base = Uri.parse('http://127.0.0.1:$kServePort');
    final Stopwatch watch = Stopwatch()..start();
    while (watch.elapsed < _probeTimeout) {
      if (_exitedEarly) return false;
      try {
        if (await _probeServer(base, password)) return true;
      } catch (_) {
        // not up yet — keep polling
      }
      await Future<void>.delayed(_probeInterval);
    }
    return false;
  }

  // ------------------------------------------------------------------
  // stop() / uninstall()
  // ------------------------------------------------------------------

  /// Kills the proot process tree. `--kill-on-exit` makes proot take its
  /// traced children down with it; the guest serve dies with the root.
  Future<void> stop() => _guarded(_stopInternal);

  /// [emitState] false lets a failed start() emit its `error` state itself
  /// without the intermediate `stopped` flicker (v1.69.6).
  Future<void> _stopInternal({bool emitState = true}) async {
    final NativeProcessHandle? process = _process;
    _process = null;
    if (process != null) {
      try {
        await process.kill();
      } catch (_) {
        // already gone
      }
      // `--kill-on-exit` only fires when PROOT observes its first tracee
      // exiting; a direct SIGKILL of proot itself auto-detaches the
      // tracees and leaves `opencode serve` running (still holding the
      // port). Sweep leftovers by cmdline — devices without toybox pkill
      // simply skip the sweep.
      await _killOrphanGuests();
    }
    if (!emitState) return;
    if (await isInstalled) {
      _emit(OpenCodeNativePhase.stopped, message: 'stopped');
    } else {
      _emit(OpenCodeNativePhase.notInstalled, message: '');
    }
  }

  /// Removes the whole embedded environment (rootfs + password +
  /// markers).
  Future<void> uninstall() => _guarded(() async {
    await _stopInternal();
    final Directory root = await _installRoot;
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
    _password = null;
    _emit(OpenCodeNativePhase.notInstalled, message: '');
  });

  /// Used by the di.dart auto-start wrapper before ANY request goes to
  /// the embedded server. Installed+stopped → boot it; already running
  /// → nothing; not installed / failed start → descriptive failure the
  /// chat surfaces as the answer's error text.
  Future<void> ensureReady() async {
    if (_state.isRunning) return;
    // v1.69.6 — AWAIT the in-flight operation instead of tailing the
    // state stream: the stream-wait could hang forever when the running
    // operation ended in `stopped` (both install() and stop() do) because
    // no further event ever arrives. Sharing the future also collapses
    // concurrent first messages into one install instead of 'busy' errors.
    final Future<void>? pending = _inFlight;
    if (pending != null) {
      try {
        await pending;
      } on OpenCodeNativeException {
        // the failed operation already surfaced its error state
      }
      if (_state.isRunning) return;
    }
    if (!await isInstalled) {
      // v1.69.0 — the bundled rootfs makes a first-touch install cheap
      // AND offline, so the first chat message now unpacks + boots the
      // machine instead of erroring. Without the bundle (forks, dev
      // builds) the honest Settings-first error stands: a network
      // install must stay an explicit user action.
      final File? bundled = await _bundledRootfsFile();
      if (bundled == null) {
        throw const OpenCodeNativeException(
          'OpenCode Native is not installed — open Settings → OpenCode '
          'Native and press Install first',
        );
      }
      await install();
      if (!await isInstalled) {
        // v1.70.2 — carry the install log into the thrown error so the
        // chat (and anywhere the exception surfaces) shows WHICH tier
        // failed and why, not just a generic failure.
        final List<String> lines = _state.logTail
            .split('\n')
            .where((String l) => l.trim().isNotEmpty)
            .toList();
        final String tail = lines.length > 12
            ? lines.sublist(lines.length - 12).join('\n')
            : lines.join('\n');
        throw OpenCodeNativeException(
          'OpenCode Native auto-install failed: ${_state.message}'
          '${tail.isEmpty ? '' : '\n\n$tail'}',
        );
      }
    }
    await start();
  }

  void dispose() {
    final NativeProcessHandle? process = _process;
    _process = null;
    if (process != null) {
      unawaited(process.kill().catchError((Object _) => false));
    }
    unawaited(_stateController.close());
  }

  // ------------------------------------------------------------------
  // Production seams
  // ------------------------------------------------------------------

  static Future<OpenCodeNativeInfo> _channelNativeInfoReader() async {
    if (!Platform.isAndroid) return const OpenCodeNativeInfo();
    try {
      final Object? raw = await const MethodChannel('zagents/native')
          .invokeMethod('getRuntimeInfo');
      if (raw is Map) {
        return OpenCodeNativeInfo(
          nativeLibraryDir: raw['nativeLibraryDir']?.toString(),
          dnsServers:
              (raw['dnsServers'] as List<dynamic>?)
                  ?.map((Object? e) => e.toString())
                  .toList() ??
              const <String>[],
          isArm64: raw['isArm64'] is bool ? raw['isArm64'] as bool : true,
        );
      }
    } on PlatformException {
      // fall through
    } on MissingPluginException {
      // fall through (unit tests, hot restart)
    }
    return const OpenCodeNativeInfo();
  }

  static Future<NativeProcessHandle> _dartIoProcessLauncher(
    String executable,
    List<String> arguments,
    Map<String, String> environment,
  ) async {
    final Process process = await Process.start(
      executable,
      arguments,
      environment: environment,
    );
    return NativeProcessHandle(
      exitCode: process.exitCode,
      kill: () async => process.kill(),
      out: _mergeStreams(process.stdout, process.stderr),
    );
  }

  /// Two output streams into one broadcast tap without extra packages.
  static Stream<List<int>> _mergeStreams(
    Stream<List<int>> a,
    Stream<List<int>> b,
  ) {
    final StreamController<List<int>> controller = StreamController<List<int>>(
      sync: true,
    );
    int open = 2;
    void done() {
      open--;
      if (open == 0) controller.close();
    }

    a.listen(
      controller.add,
      onError: controller.addError,
      onDone: done,
      cancelOnError: false,
    );
    b.listen(
      controller.add,
      onError: controller.addError,
      onDone: done,
      cancelOnError: false,
    );
    return controller.stream;
  }

  static Future<bool> _httpProbeServer(Uri baseUrl, String password) async {
    final http.Client client = http.Client();
    try {
      final http.Response response = await client
          .get(
            Uri.parse('$baseUrl/api/info'),
            headers: <String, String>{
              'authorization':
                  'Basic ${base64Encode(utf8.encode('opencode:$password'))}',
            },
          )
          .timeout(const Duration(seconds: 5));
      return response.statusCode == HttpStatus.ok;
    } finally {
      client.close();
    }
  }

  /// Samples the growing rootfs (`du -sk`) while an extraction tier
  /// runs and emits monotonic 2-98% progress. Expected size derives
  /// from the bundle (~2.85x gzip for this image). Null for tiny bundles
  /// (tests, dev) or when no size reader can work on this platform.
  Timer? _startExtractionProgress(File bundled, Directory rootfs) {
    final int bundleBytes = bundled.lengthSync();
    if (bundleBytes < 1024 * 1024) return null;
    double maxProgress = 0.0;
    bool sampling = false;
    return Timer.periodic(const Duration(milliseconds: 800), (_) async {
      if (sampling) return;
      sampling = true;
      try {
        final int? kb = await _dirSizeReader(rootfs.path);
        if (kb == null) return;
        final double clamped = progressFor(
          extractedBytes: kb * 1024,
          bundleBytes: bundleBytes,
        );
        if (clamped <= maxProgress) return;
        maxProgress = clamped;
        _emit(
          OpenCodeNativePhase.installing,
          message: 'extracting bundled rootfs',
          progress: clamped,
        );
      } catch (_) {
        // progress sampling is best-effort — never break the install
      } finally {
        sampling = false;
      }
    });
  }

  /// Pure progress math for the extraction sampler (visible for tests):
  /// extracted/expected clamped into an honest 2-98% window, where the
  /// expected unpacked size is ~2.85x the gzip bundle for this image.
  @visibleForTesting
  static double progressFor({
    required int extractedBytes,
    required int bundleBytes,
  }) {
    final int expectedBytes = (bundleBytes * 2.85).round();
    if (expectedBytes <= 0) return 0.02;
    return (extractedBytes / expectedBytes).clamp(0.02, 0.98).toDouble();
  }

  /// `du -sk` through toybox (Android only); null when unavailable.
  static Future<int?> _duDirSizeKb(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      final ProcessResult result = await Process.run('/system/bin/du', <String>[
        '-sk',
        path,
      ]);
      if (result.exitCode != 0) return null;
      final String out = (result.stdout as String).trim();
      if (out.isEmpty) return null;
      return int.tryParse(out.split(RegExp(r'\s+')).first);
    } catch (_) {
      return null;
    }
  }

  /// Recreates [dir] empty. Every extraction tier starts from a clean
  /// tree and a failed install leaves nothing behind (v1.69.6).
  Future<void> _resetDir(Directory dir) async {
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
  }

  /// v1.69.6 — refuses an unpack the device cannot hold. A channel that
  /// cannot answer (older APKs, unit tests) skips the gate instead of
  /// failing a healthy install.
  Future<void> _ensureFreeSpace(String path, int floorBytes) async {
    final int? free = await _readFreeBytes(path);
    if (free == null || free >= floorBytes) return;
    const double gb = 1024 * 1024 * 1024;
    _emit(
      OpenCodeNativePhase.error,
      message:
          'not enough free space: need at least '
          '${(floorBytes / gb).toStringAsFixed(1)} GB, have '
          '${(free / gb).toStringAsFixed(1)} GB free',
    );
    throw const OpenCodeNativeException(
      'not enough free space for the Ubuntu rootfs',
    );
  }

  /// Best-effort sweep of guest processes that outlived their proot
  /// parent (v1.69.6): a SIGKILLed proot auto-detaches its tracees, so
  /// `opencode serve` can keep running and hold the serve port. toybox
  /// pkill matches /proc cmdlines; devices without it skip the sweep.
  Future<void> _killOrphanGuests() async {
    if (!Platform.isAndroid) return;
    const List<List<String>> sweeps = <List<String>>[
      <String>['-f', 'opencode serve --port $kServePort'],
      <String>['-f', kProotBinary],
    ];
    for (final List<String> args in sweeps) {
      try {
        await Process.run('/system/bin/pkill', args);
      } catch (_) {
        // no pkill on this build — nothing to sweep
      }
    }
  }

  static Future<int?> _channelFreeSpaceReader(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      final Object? raw = await const MethodChannel('zagents/native')
          .invokeMethod('getDiskInfo', <String, Object?>{'path': path});
      if (raw is Map) {
        final Object? free = raw['freeBytes'];
        return free is num ? free.toInt() : null;
      }
    } on PlatformException {
      // no disk facts — the caller skips the space gate
    } on MissingPluginException {
      // unit tests, hot restart
    }
    return null;
  }

  static Future<Directory> _documentsInstallDir() async {
    final Directory base = await getApplicationDocumentsDirectory();
    final Directory dir = Directory('${base.path}/opencode-native');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static String _randomPassword() {
    final Random random = Random.secure();
    final StringBuffer out = StringBuffer();
    for (int i = 0; i < 32; i++) {
      out.write('0123456789abcdef'[random.nextInt(16)]);
    }
    return out.toString();
  }

  /// Streams [url] into [sink], verifying [expectedSha256] over the
  /// received bytes; progress reports downloaded/total or null when the
  /// server did not announce a size.
  Future<void> _streamingTarballDownloader(
    Uri url,
    String expectedSha256,
    IOSink sink,
    void Function(double?) onProgress,
  ) async {
    final bool ownsClient = _injectedHttpClient == null;
    final http.Client client = _injectedHttpClient ?? http.Client();
    try {
      // v1.69.6 — a stalled connection used to hang the install forever
      // with a frozen percentage; both the connect and the body are now
      // bounded.
      final http.StreamedResponse response = await client
          .send(http.Request('GET', url))
          .timeout(const Duration(minutes: 2));
      if (response.statusCode != HttpStatus.ok) {
        throw OpenCodeNativeException(
          'HTTP ${response.statusCode} for rootfs download',
        );
      }
      final int? total = response.contentLength;
      int received = 0;
      final _DigestSink digestSink = _DigestSink();
      final ByteConversionSink shaSink = sha256.startChunkedConversion(
        digestSink,
      );
      await for (final List<int> chunk in response.stream.timeout(
        const Duration(minutes: 2),
      )) {
        sink.add(chunk);
        shaSink.add(chunk);
        received += chunk.length;
        if (total != null && total > 0) {
          onProgress(received / total);
        } else {
          onProgress(null);
        }
      }
      shaSink.close();
      final String actual = digestSink.digest.toString();
      if (actual != expectedSha256.toLowerCase()) {
        throw OpenCodeNativeException(
          'SHA-256 mismatch: expected $expectedSha256, got $actual',
        );
      }
    } finally {
      if (ownsClient) client.close();
    }
  }
}

/// Collects the [Digest] a chunked `sha256` conversion pushes at close.
class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}

/// Byte-granular reader over a chunk stream — lets the tar parser ask
/// for exactly N bytes while the gzip decoder pushes arbitrary-size
/// chunks. Short reads (stream end before N) return null.
class _ChunkReader {
  _ChunkReader(Stream<List<int>> stream)
    : _iterator = StreamIterator<List<int>>(stream);

  final StreamIterator<List<int>> _iterator;
  List<int>? _chunk;
  int _pos = 0;
  bool _done = false;

  Future<bool> _advance() async {
    if (_done) return false;
    if (await _iterator.moveNext()) {
      _chunk = _iterator.current;
      _pos = 0;
      return true;
    }
    _done = true;
    _chunk = null;
    return false;
  }

  /// Returns exactly [n] bytes, or null when the stream ends first.
  Future<Uint8List?> take(int n) async {
    if (n == 0) return Uint8List(0);
    final BytesBuilder builder = BytesBuilder(copy: true);
    int need = n;
    while (need > 0) {
      final List<int>? chunk = _chunk;
      if (chunk == null || _pos >= chunk.length) {
        if (!await _advance()) return null; // truncated
      }
      final List<int> c = _chunk!;
      final int avail = c.length - _pos;
      final int takeN = avail < need ? avail : need;
      builder.add(c.sublist(_pos, _pos + takeN));
      _pos += takeN;
      need -= takeN;
    }
    return builder.takeBytes();
  }

  /// Discards [n] bytes without materializing them in one piece.
  Future<void> skip(int n) async {
    int need = n;
    while (need > 0) {
      final List<int>? chunk = _chunk;
      if (chunk == null || _pos >= chunk.length) {
        // Truncated — the caller's next take() reports it.
        if (!await _advance()) return;
      }
      final List<int> c = _chunk!;
      final int avail = c.length - _pos;
      final int drop = avail < need ? avail : need;
      _pos += drop;
      need -= drop;
    }
  }
}
