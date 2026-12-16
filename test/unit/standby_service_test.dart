import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/models/cron_job.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/services/standby_service.dart';

import '../support/test_doubles.dart';

/// v1.67.0 — the assistant standby: one long-lived foreground-service hold
/// that keeps the process alive BETWEEN agent runs so the cron scheduler
/// keeps firing on time while the app is minimized. The notification body
/// reports the enabled-job count and the EARLIEST next fire.
void main() {
  CronJob job(
    String id, {
    int? nextRunAtMs,
    bool enabled = true,
  }) => CronJob(
    id: id,
    name: 'Job $id',
    expression: '@daily',
    enabled: enabled,
    createdAtMs: 0,
    nextRunAtMs: nextRunAtMs,
  );

  test('apply ON starts the standby with the next-fire body', () async {
    final RecordingBackgroundRun background = RecordingBackgroundRun();
    final StandbyService service = StandbyService(
      background: background,
      readSettings: () => AppSettings(backgroundStandby: true),
      readCronState: () => CronState(
        jobs: <CronJob>[
          job(
            'a',
            nextRunAtMs: DateTime(2026, 1, 15, 9).millisecondsSinceEpoch,
          ),
          job(
            'b',
            nextRunAtMs: DateTime(2026, 1, 15, 7).millisecondsSinceEpoch,
          ),
        ],
      ),
    );
    await service.apply();
    expect(background.standbyActive, isTrue);
    expect(background.isActive, isTrue);
    // The body counts enabled jobs and reports the EARLIEST next fire.
    expect(background.standbyText, contains('2'));
    expect(background.standbyText, contains('15/01 07:00'));
    await service.dispose();
  });

  test('apply with no enabled jobs reports the honest empty body', () async {
    final RecordingBackgroundRun background = RecordingBackgroundRun();
    final StandbyService service = StandbyService(
      background: background,
      readSettings: () => AppSettings(backgroundStandby: true),
      readCronState: () => CronState(
        jobs: <CronJob>[job('paused', enabled: false, nextRunAtMs: 1)],
      ),
    );
    await service.apply();
    expect(background.standbyActive, isTrue);
    expect(background.standbyText, contains('no active jobs'));
    await service.dispose();
  });

  test('apply OFF stops the hold; repeated applies are no-ops', () async {
    final RecordingBackgroundRun background = RecordingBackgroundRun();
    final StandbyService service = StandbyService(
      background: background,
      readSettings: () => AppSettings(backgroundStandby: true),
      readCronState: () => const CronState(),
    );
    await service.apply();
    await service.apply(); // idempotent: still exactly ONE startStandby.
    expect(
      background.calls.where((String c) => c.startsWith('startStandby:')),
      hasLength(1),
    );

    final StandbyService off = StandbyService(
      background: background,
      readSettings: () => AppSettings(),
      readCronState: () => const CronState(),
    );
    await off.apply();
    expect(background.standbyActive, isFalse);
    expect(background.calls, contains('stopStandby'));
    await off.apply(); // idempotent release.
    expect(
      background.calls.where((String c) => c == 'stopStandby'),
      hasLength(1),
    );
    await service.dispose();
  });

  test('updateStandby is a no-op while standby is off', () async {
    final RecordingBackgroundRun background = RecordingBackgroundRun();
    final StandbyService service = StandbyService(
      background: background,
      readSettings: () => AppSettings(),
      readCronState: () => const CronState(),
    );
    await service.apply();
    expect(background.standbyActive, isFalse);
    expect(background.calls, isEmpty);
    await background.updateStandby('ignored');
    expect(background.calls, isEmpty);
    await service.dispose();
  });
}
