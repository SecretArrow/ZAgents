import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/services/opencode_task_model.dart';
import 'package:zagents/services/opencode_task_repository.dart';

void main() {
  group('OpenCodeTaskRepository', () {
    test('empty store — list is empty and find returns null', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      expect(await repo.list(), isEmpty);
      expect(await repo.find('task-1'), isNull);

      // Nothing running: the boot sweep must stay a quiet no-op.
      await repo.markInterruptedAtBoot();
      expect(await repo.list(), isEmpty);
    });

    test('save → find roundtrips the full record', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      final OpenCodeTaskRecord record = OpenCodeTaskRecord(
        id: 'task-1',
        objective: 'deploy the site',
        conversationKey: 'task-task-1',
        sessionId: 'sess_1',
        status: OpenCodeTaskStatus.awaitingApproval,
        maxSteps: 12,
        completedSteps: 3,
        logs: <OpenCodeTaskLogEntry>[
          OpenCodeTaskLogEntry(
            level: OpenCodeTaskLogLevel.info,
            message: 'prompted the session',
            at: DateTime(2026, 2, 1, 10, 30),
          ),
          OpenCodeTaskLogEntry(
            level: OpenCodeTaskLogLevel.approval,
            message: 'approval requested',
          ),
        ],
        artifacts: <String>['/srv/index.html', '/srv/app.js'],
        approval: const OpenCodeApprovalRequest(
          action: 'run deploy.sh',
          consequences: 'publishes to production',
        ),
        providerId: 'anthropic',
        modelId: 'claude-sonnet-4',
        createdAt: DateTime(2026, 2, 1, 9),
        updatedAt: DateTime(2026, 2, 1, 10, 31),
        startedAt: DateTime(2026, 2, 1, 9, 1),
      );
      await repo.save(record);

      final OpenCodeTaskRecord? loaded = await repo.find('task-1');
      expect(loaded, isNotNull);
      expect(loaded!.id, 'task-1');
      expect(loaded.objective, 'deploy the site');
      expect(loaded.conversationKey, 'task-task-1');
      expect(loaded.sessionId, 'sess_1');
      expect(loaded.status, OpenCodeTaskStatus.awaitingApproval);
      expect(loaded.maxSteps, 12);
      expect(loaded.completedSteps, 3);
      expect(loaded.logs, hasLength(2));
      expect(loaded.logs.first.level, OpenCodeTaskLogLevel.info);
      expect(loaded.logs.first.message, 'prompted the session');
      expect(loaded.logs.first.at, DateTime(2026, 2, 1, 10, 30));
      expect(loaded.logs.last.level, OpenCodeTaskLogLevel.approval);
      expect(loaded.logs.last.at, isNull);
      expect(loaded.artifacts, <String>['/srv/index.html', '/srv/app.js']);
      expect(loaded.approval?.action, 'run deploy.sh');
      expect(loaded.approval?.consequences, 'publishes to production');
      expect(loaded.providerId, 'anthropic');
      expect(loaded.modelId, 'claude-sonnet-4');
      expect(loaded.error, isNull);
      expect(loaded.createdAt, DateTime(2026, 2, 1, 9));
      expect(loaded.updatedAt, DateTime(2026, 2, 1, 10, 31));
      expect(loaded.startedAt, DateTime(2026, 2, 1, 9, 1));
      expect(loaded.finishedAt, isNull);
    });

    test('list orders newest first by createdAt', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      // Saved oldest first on purpose: ordering must come from
      // createdAt, not from insertion order.
      final OpenCodeTaskRecord oldest = OpenCodeTaskRecord(
        id: 'task-old',
        objective: 'old objective',
        conversationKey: 'task-task-old',
        createdAt: DateTime(2026, 2, 1),
      );
      final OpenCodeTaskRecord middle = OpenCodeTaskRecord(
        id: 'task-mid',
        objective: 'mid objective',
        conversationKey: 'task-task-mid',
        createdAt: DateTime(2026, 2, 2),
      );
      final OpenCodeTaskRecord newest = OpenCodeTaskRecord(
        id: 'task-new',
        objective: 'new objective',
        conversationKey: 'task-task-new',
        createdAt: DateTime(2026, 2, 3),
      );
      await repo.save(oldest);
      await repo.save(middle);
      await repo.save(newest);

      expect(
        (await repo.list()).map((OpenCodeTaskRecord r) => r.id).toList(),
        <String>['task-new', 'task-mid', 'task-old'],
      );
    });

    test('rows without a createdAt sort last', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeTaskRepository.kPrefsKey:
            '{"t-old":{"id":"t-old","objective":"o",'
            '"conversationKey":"task-t-old",'
            '"createdAt":"2026-02-01T00:00:00.000"},'
            '"t-new":{"id":"t-new","objective":"o",'
            '"conversationKey":"task-t-new",'
            '"createdAt":"2026-02-03T00:00:00.000"},'
            '"t-nodate":{"id":"t-nodate","objective":"o",'
            '"conversationKey":"t"}}',
      });
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      expect(
        (await repo.list()).map((OpenCodeTaskRecord r) => r.id).toList(),
        <String>['t-new', 't-old', 't-nodate'],
      );
    });

    test('save upserts — the same id overwrites the previous row',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      final OpenCodeTaskRecord running = OpenCodeTaskRecord(
        id: 'task-1',
        objective: 'deploy the site',
        conversationKey: 'task-task-1',
        status: OpenCodeTaskStatus.running,
        createdAt: DateTime(2026, 2, 1),
      );
      await repo.save(running);
      await repo.save(
        running.copyWith(
          status: OpenCodeTaskStatus.completed,
          finishedAt: DateTime(2026, 2, 1, 12),
        ),
      );

      final OpenCodeTaskRecord? loaded = await repo.find('task-1');
      expect(loaded?.status, OpenCodeTaskStatus.completed);
      expect(loaded?.finishedAt, DateTime(2026, 2, 1, 12));
      expect(await repo.list(), hasLength(1));
    });

    test('remove drops the row; an absent id is a no-op', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      await repo.save(
        OpenCodeTaskRecord(
          id: 'task-1',
          objective: 'objective',
          conversationKey: 'task-task-1',
          createdAt: DateTime(2026, 2, 1),
        ),
      );
      await repo.remove('task-1');
      expect(await repo.find('task-1'), isNull);
      expect(await repo.list(), isEmpty);

      await expectLater(repo.remove('never-saved'), completes);
      expect(await repo.list(), isEmpty);
    });

    test('clear wipes every stored task', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      await repo.save(
        OpenCodeTaskRecord(
          id: 'task-1',
          objective: 'first',
          conversationKey: 'task-task-1',
          createdAt: DateTime(2026, 2, 1),
        ),
      );
      await repo.save(
        OpenCodeTaskRecord(
          id: 'task-2',
          objective: 'second',
          conversationKey: 'task-task-2',
          createdAt: DateTime(2026, 2, 2),
        ),
      );

      await repo.clear();

      expect(await repo.list(), isEmpty);
      expect(await repo.find('task-1'), isNull);
      expect(await repo.find('task-2'), isNull);
    });

    test('corrupted stored JSON degrades to an empty repository',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeTaskRepository.kPrefsKey: '{not json',
      });
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      expect(await repo.list(), isEmpty);
      expect(await repo.find('task-1'), isNull);
    });

    test('a non-map JSON payload degrades to an empty repository',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeTaskRepository.kPrefsKey: '[1,2,3]',
      });
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      expect(await repo.list(), isEmpty);
      expect(await repo.find('task-1'), isNull);
    });

    test('damaged rows are skipped, readable ones survive', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeTaskRepository.kPrefsKey:
            '{"t-ok":{"id":"t-ok","objective":"fine",'
            '"conversationKey":"task-t-ok","status":"running",'
            '"createdAt":"2026-02-01T00:00:00.000"},'
            '"t-bad":"not-a-map",'
            '"t-nokey":{"objective":"no id at all"},'
            '"t-empty":{"id":"","objective":"empty id",'
            '"conversationKey":"t"}}',
      });
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      final List<OpenCodeTaskRecord> rows = await repo.list();
      expect(rows, hasLength(1));
      expect(rows.first.id, 't-ok');
      expect(rows.first.objective, 'fine');
      expect(rows.first.status, OpenCodeTaskStatus.running);
      expect(await repo.find('t-bad'), isNull);
      expect(await repo.find('t-nokey'), isNull);
      expect(await repo.find('t-empty'), isNull);
    });

    test('markInterruptedAtBoot flips running to interrupted', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository repo =
          await OpenCodeTaskRepository.create();

      final OpenCodeTaskRecord running = OpenCodeTaskRecord(
        id: 'task-run',
        objective: 'run me',
        conversationKey: 'task-task-run',
        status: OpenCodeTaskStatus.running,
        createdAt: DateTime(2026, 2, 1),
      );
      final OpenCodeTaskRecord waiting = OpenCodeTaskRecord(
        id: 'task-wait',
        objective: 'waiting for the user',
        conversationKey: 'task-task-wait',
        status: OpenCodeTaskStatus.awaitingApproval,
        createdAt: DateTime(2026, 2, 2),
      );
      final OpenCodeTaskRecord done = OpenCodeTaskRecord(
        id: 'task-done',
        objective: 'all done',
        conversationKey: 'task-task-done',
        status: OpenCodeTaskStatus.completed,
        createdAt: DateTime(2026, 2, 3),
      );
      final OpenCodeTaskRecord queued = OpenCodeTaskRecord(
        id: 'task-pend',
        objective: 'never started',
        conversationKey: 'task-task-pend',
        status: OpenCodeTaskStatus.pending,
        createdAt: DateTime(2026, 2, 4),
      );
      await repo.save(running);
      await repo.save(waiting);
      await repo.save(done);
      await repo.save(queued);

      await repo.markInterruptedAtBoot();

      final OpenCodeTaskRecord? flipped = await repo.find('task-run');
      expect(flipped?.status, OpenCodeTaskStatus.interrupted);
      expect(flipped?.logs, hasLength(1));
      expect(flipped?.logs.single.level, OpenCodeTaskLogLevel.info);
      expect(flipped?.logs.single.message,
          'app restarted mid-run — resume manually');

      // Everything not running stays exactly as saved.
      final OpenCodeTaskRecord? wait = await repo.find('task-wait');
      expect(wait?.status, OpenCodeTaskStatus.awaitingApproval);
      expect(wait?.logs, isEmpty);
      final OpenCodeTaskRecord? complete = await repo.find('task-done');
      expect(complete?.status, OpenCodeTaskStatus.completed);
      expect(complete?.logs, isEmpty);
      final OpenCodeTaskRecord? pending = await repo.find('task-pend');
      expect(pending?.status, OpenCodeTaskStatus.pending);
      expect(pending?.logs, isEmpty);
      expect(await repo.list(), hasLength(4));

      // The flip is persisted, not just in-memory.
      final OpenCodeTaskRepository reloaded =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRecord? reread =
          await reloaded.find('task-run');
      expect(reread?.status, OpenCodeTaskStatus.interrupted);
      expect(reread?.logs.single.message,
          'app restarted mid-run — resume manually');
    });

    test('saved tasks survive a second create() from the same store',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeTaskRepository first =
          await OpenCodeTaskRepository.create();
      await first.save(
        OpenCodeTaskRecord(
          id: 'task-9',
          objective: 'survivor',
          conversationKey: 'task-task-9',
          sessionId: 'sess_9',
          status: OpenCodeTaskStatus.awaitingApproval,
          maxSteps: 6,
          completedSteps: 2,
          logs: <OpenCodeTaskLogEntry>[
            OpenCodeTaskLogEntry(
              level: OpenCodeTaskLogLevel.tool,
              message: 'ran bash',
              at: DateTime(2026, 2, 1, 8),
            ),
          ],
          artifacts: <String>['/srv/out.txt'],
          approval: const OpenCodeApprovalRequest(
            action: 'run deploy.sh',
            consequences: 'publishes to production',
          ),
          providerId: 'anthropic',
          modelId: 'claude-sonnet-4',
          error: 'stale error text',
          createdAt: DateTime(2026, 2, 1),
          updatedAt: DateTime(2026, 2, 1, 8),
          startedAt: DateTime(2026, 2, 1, 7),
          finishedAt: DateTime(2026, 2, 1, 9),
        ),
      );

      // The second repository re-reads the store the first one wrote
      // (the same mock SharedPreferences backs both create() calls), so
      // every field below has survived the JSON encode/decode path.
      final OpenCodeTaskRepository second =
          await OpenCodeTaskRepository.create();

      final OpenCodeTaskRecord? entry = await second.find('task-9');
      expect(entry?.objective, 'survivor');
      expect(entry?.sessionId, 'sess_9');
      expect(entry?.status, OpenCodeTaskStatus.awaitingApproval);
      expect(entry?.maxSteps, 6);
      expect(entry?.completedSteps, 2);
      expect(entry?.logs, hasLength(1));
      expect(entry?.logs.first.message, 'ran bash');
      expect(entry?.logs.first.at, DateTime(2026, 2, 1, 8));
      expect(entry?.artifacts, <String>['/srv/out.txt']);
      expect(entry?.approval?.action, 'run deploy.sh');
      expect(entry?.approval?.consequences, 'publishes to production');
      expect(entry?.providerId, 'anthropic');
      expect(entry?.modelId, 'claude-sonnet-4');
      expect(entry?.error, 'stale error text');
      expect(entry?.createdAt, DateTime(2026, 2, 1));
      expect(entry?.updatedAt, DateTime(2026, 2, 1, 8));
      expect(entry?.startedAt, DateTime(2026, 2, 1, 7));
      expect(entry?.finishedAt, DateTime(2026, 2, 1, 9));
      expect(await second.list(), hasLength(1));
    });
  });

  group('OpenCodeTaskRecord model', () {
    test('withLog caps the journal at kOpenCodeTaskLogCap entries', () {
      OpenCodeTaskRecord record = const OpenCodeTaskRecord(
        id: 'task-cap',
        objective: 'chatty task',
        conversationKey: 'task-task-cap',
      );
      for (int i = 0; i < 205; i++) {
        record = record.withLog(
          OpenCodeTaskLogEntry(
            level: OpenCodeTaskLogLevel.tool,
            message: 'line $i',
          ),
        );
      }

      expect(record.logs, hasLength(kOpenCodeTaskLogCap));
      // The ring journal drops the OLDEST lines: 205 appended, the
      // newest 200 kept, so 'line 5' is the first survivor.
      expect(record.logs.first.message, 'line 5');
      expect(record.logs.last.message, 'line 204');
    });

    test('withArtifacts merges, dedupes and preserves order', () {
      const OpenCodeTaskRecord base = OpenCodeTaskRecord(
        id: 'task-art',
        objective: 'build things',
        conversationKey: 'task-task-art',
        artifacts: <String>['/srv/a.txt', '/srv/b.txt'],
      );

      final OpenCodeTaskRecord merged = base.withArtifacts(
        <String>['/srv/b.txt', '/srv/new.txt', ''],
      );

      expect(
        merged.artifacts,
        <String>['/srv/a.txt', '/srv/b.txt', '/srv/new.txt'],
      );
    });

    test('withApproval pauses on the request', () {
      const OpenCodeTaskRecord base = OpenCodeTaskRecord(
        id: 'task-appr',
        objective: 'risky objective',
        conversationKey: 'task-task-appr',
        status: OpenCodeTaskStatus.running,
      );
      const OpenCodeApprovalRequest request = OpenCodeApprovalRequest(
        action: 'delete the prod database',
        consequences: 'data loss, no undo',
      );

      final OpenCodeTaskRecord paused = base.withApproval(request);

      expect(paused.status, OpenCodeTaskStatus.awaitingApproval);
      expect(paused.approval?.action, 'delete the prod database');
      expect(paused.approval?.consequences, 'data loss, no undo');
    });

    test('clearApproval drops the request and keeps the rest', () {
      const OpenCodeTaskRecord paused = OpenCodeTaskRecord(
        id: 'task-appr',
        objective: 'risky objective',
        conversationKey: 'task-task-appr',
        status: OpenCodeTaskStatus.awaitingApproval,
        approval: OpenCodeApprovalRequest(
          action: 'delete the prod database',
          consequences: 'data loss, no undo',
        ),
      );

      final OpenCodeTaskRecord cleared = paused.clearApproval();

      expect(cleared.approval, isNull);
      // Status moves on via a later copy — clearApproval only drops.
      expect(cleared.status, OpenCodeTaskStatus.awaitingApproval);
      expect(cleared.id, 'task-appr');
      expect(cleared.objective, 'risky objective');
    });

    test('copyWith replaces non-null fields, leaves the rest alone', () {
      final OpenCodeTaskRecord base = OpenCodeTaskRecord(
        id: 'task-copy',
        objective: 'original objective',
        conversationKey: 'task-task-copy',
        sessionId: 'sess_orig',
        status: OpenCodeTaskStatus.running,
        maxSteps: 8,
        completedSteps: 2,
        providerId: 'anthropic',
        modelId: 'claude-sonnet-4',
        createdAt: DateTime(2026, 2, 1),
        updatedAt: DateTime(2026, 2, 1, 12),
        startedAt: DateTime(2026, 2, 1, 12, 1),
      );

      final OpenCodeTaskRecord copy = base.copyWith(
        sessionId: 'sess_new',
        status: OpenCodeTaskStatus.completed,
        completedSteps: 8,
        updatedAt: DateTime(2026, 2, 1, 13),
        finishedAt: DateTime(2026, 2, 1, 13, 30),
      );

      // Identity fields never change through copyWith.
      expect(copy.id, 'task-copy');
      expect(copy.objective, 'original objective');
      expect(copy.conversationKey, 'task-task-copy');
      // Untouched null-arg fields keep their previous values.
      expect(copy.maxSteps, 8);
      expect(copy.providerId, 'anthropic');
      expect(copy.modelId, 'claude-sonnet-4');
      expect(copy.error, isNull);
      expect(copy.createdAt, DateTime(2026, 2, 1));
      expect(copy.startedAt, DateTime(2026, 2, 1, 12, 1));
      // Non-null arguments replace the previous values.
      expect(copy.sessionId, 'sess_new');
      expect(copy.status, OpenCodeTaskStatus.completed);
      expect(copy.completedSteps, 8);
      expect(copy.updatedAt, DateTime(2026, 2, 1, 13));
      expect(copy.finishedAt, DateTime(2026, 2, 1, 13, 30));
    });

    test('fromJson ignores unknown keys and keeps defaults', () {
      final OpenCodeTaskRecord record = OpenCodeTaskRecord.fromJson(
        <String, dynamic>{
          'id': 'task-unknown',
          'objective': 'objective',
          'conversationKey': 'task-task-unknown',
          'createdAtMs': 1234,
          'extra': <String, dynamic>{'nested': true},
        },
      );

      expect(record.id, 'task-unknown');
      expect(record.objective, 'objective');
      expect(record.conversationKey, 'task-task-unknown');
      expect(record.status, OpenCodeTaskStatus.pending);
      expect(record.sessionId, isNull);
      expect(record.maxSteps, 8);
      expect(record.completedSteps, 0);
      expect(record.logs, isEmpty);
      expect(record.artifacts, isEmpty);
      expect(record.approval, isNull);
      expect(record.providerId, isNull);
      expect(record.createdAt, isNull);
    });

    test('fromJson degrades corrupt field types instead of throwing', () {
      final OpenCodeTaskRecord record = OpenCodeTaskRecord.fromJson(
        <String, dynamic>{
          'id': 'task-corrupt',
          'objective': 42,
          'conversationKey': 'task-task-corrupt',
          'sessionId': 7,
          'status': 'banana',
          'maxSteps': 'lots',
          'completedSteps': 3.5,
          'logs': <dynamic>[
            <String, dynamic>{
              'level': 'tool',
              'message': 'ran bash',
              'at': 'not-a-date',
            },
            'not-a-map',
            <String, dynamic>{'message': 'no level'},
          ],
          'artifacts': <dynamic>['/srv/x.txt', 9, '', '/srv/y.txt'],
          'approval': <String, dynamic>{
            'action': 11,
            'consequences': 'emails everyone',
          },
          'providerId': true,
          'createdAt': 99,
        },
      );

      expect(record.id, 'task-corrupt');
      expect(record.objective, isEmpty);
      expect(record.conversationKey, 'task-task-corrupt');
      expect(record.sessionId, isNull);
      expect(record.maxSteps, 8);
      expect(record.completedSteps, 3);
      expect(record.logs, hasLength(2));
      expect(record.logs.first.level, OpenCodeTaskLogLevel.tool);
      expect(record.logs.first.at, isNull);
      expect(record.logs.last.level, OpenCodeTaskLogLevel.info);
      expect(record.logs.last.message, 'no level');
      expect(record.artifacts, <String>['/srv/x.txt', '/srv/y.txt']);
      expect(record.approval?.action, isEmpty);
      expect(record.approval?.consequences, 'emails everyone');
      expect(record.providerId, isNull);
      expect(record.createdAt, isNull);
    });

    test('fromJson decodes an unknown status name as pending', () {
      final OpenCodeTaskRecord record = OpenCodeTaskRecord.fromJson(
        <String, dynamic>{
          'id': 'task-status',
          'objective': 'objective',
          'conversationKey': 'task-task-status',
          'status': 'banana',
        },
      );

      expect(record.status, OpenCodeTaskStatus.pending);
    });
  });
}
