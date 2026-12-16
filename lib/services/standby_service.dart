import 'dart:async';

import '../l10n/app_strings.dart';
import '../models/cron_job.dart' show CronJob, CronState;
import '../models/models.dart' show AppSettings;
import 'background_service.dart';

/// v1.67.0 — the assistant standby.
///
/// The foreground service used to be held ONLY while an agent run was
/// active; between runs Android was free to freeze the process, so cron
/// jobs silently stopped firing the moment the user minimized the app or
/// turned the screen off — the "assistant" was only alive while watched.
/// The standby is ONE long-lived hold on the same service
/// ([BackgroundRun.startStandby]) that survives BETWEEN runs, so the
/// cron scheduler's tick keeps running and jobs fire on time.
///
/// The standby notification is informational: the enabled-job count plus
/// the next scheduled fire time. While an agent run also holds the
/// service, the run's step text owns the notification (the standby text
/// heals on the next refresh). Every refresh re-arms the native wake
/// lock's 2-hour safety valve, so the CPU never sleeps through a
/// schedule.
///
/// [apply] is idempotent and reads the [AppSettings.backgroundStandby]
/// toggle: called once at boot (main), on every settings change (the
/// HomeShell listener) and from the Settings / Cron screen toggles.
class StandbyService {
  StandbyService({
    required this.background,
    required this.readSettings,
    required this.readCronState,
    this.refreshInterval = const Duration(minutes: 10),
  });

  final BackgroundRun background;

  /// Live settings read — the [AppSettings.backgroundStandby] source of
  /// truth, and the language for the localized notification text.
  final AppSettings Function() readSettings;

  /// Live cron state read — the enabled-job count + next fire of the
  /// standby notification body.
  final CronState Function() readCronState;

  /// How often the standby notification text is refreshed (and the wake
  /// lock re-armed). Comfortably below the native 2-hour wake-lock valve.
  final Duration refreshInterval;

  Timer? _timer;

  /// Whether the standby hold is currently active.
  bool get isActive => background.standbyActive;

  /// Idempotent: starts the standby hold when the settings toggle is on,
  /// stops it when off. Safe to call at every boot and on every settings
  /// write — a double apply while unchanged touches nothing.
  Future<void> apply() async {
    if (readSettings().backgroundStandby) {
      await _start();
    } else {
      await _stop();
    }
  }

  Future<void> _start() async {
    final AppStrings strings = _strings();
    await background.startStandby(
      title: strings.standbyNotifTitle,
      text: _body(),
    );
    // The periodic refresh keeps the notification honest (next fire
    // time) and re-arms the native wake lock — see [refreshInterval].
    _timer ??= Timer.periodic(refreshInterval, (_) {
      if (!background.standbyActive) return;
      unawaited(background.updateStandby(_body()));
    });
  }

  Future<void> _stop() async {
    _timer?.cancel();
    _timer = null;
    await background.stopStandby();
  }

  /// Cancels the refresh timer and releases the standby hold — container
  /// teardown and tests. The app-lifetime provider never calls this.
  Future<void> dispose() async {
    _timer?.cancel();
    _timer = null;
    await background.stopStandby();
  }

  AppStrings _strings() => appStringsFor(readSettings().languageCode);

  /// The notification body: enabled-job count + the earliest next fire.
  String _body() {
    final CronState cron = readCronState();
    final List<CronJob> enabled = cron.jobs
        .where((job) => job.enabled && job.nextRunAtMs != null)
        .toList(growable: false);
    if (enabled.isEmpty) {
      return _strings().standbyNotifBody(0, '');
    }
    int nextMs = enabled.first.nextRunAtMs!;
    for (final job in enabled) {
      final int? ms = job.nextRunAtMs;
      if (ms != null && ms < nextMs) nextMs = ms;
    }
    return _strings().standbyNotifBody(enabled.length, _format(nextMs));
  }

  /// Compact fixed-format fire time: `dd/MM HH:mm` (locale-independent).
  static String _format(int millisecondsSinceEpoch) {
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(
      millisecondsSinceEpoch,
    );
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.day)}/${two(t.month)} ${two(t.hour)}:${two(t.minute)}';
  }
}
