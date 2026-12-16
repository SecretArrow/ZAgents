import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/models/cron_job.dart';
import 'package:zagents/services/cron_control.dart';
import 'package:zagents/services/cron_repository.dart';
import 'package:zagents/services/cron_scheduler.dart';
import 'package:zagents/services/tool_executor.dart';

import '../support/test_doubles.dart';

/// v1.67.0 — the agent's scheduled-task tools.
///
/// [CronControlLogic] is the store-facing half: the same persisted cron
/// rows the Cron screen edits, created/toggled/deleted model-facing with
/// session separation (a chat-action job defaults its fire target to the
/// CALLING conversation, never another chat). The executor half
/// (`cron_*` tools) validates arguments and JSON-encodes the results.
void main() {
  // Fixed anchor: Wednesday 2026-01-14 10:30 local.
  final DateTime now = DateTime(2026, 1, 14, 10, 30);

  group('CronControlLogic (store-facing)', () {
    late ProviderContainer container;
    late CronControlLogic logic;

    void boot({CronState? seed}) {
      container = ProviderContainer(
        overrides: <Override>[
          cronRepositoryProvider.overrideWithValue(MemoryCronRepository(seed)),
          cronClockProvider.overrideWithValue(() => now),
        ],
      );
      logic = CronControlLogic(
        controller: container.read(cronJobsProvider.notifier),
        readState: () => container.read(cronJobsProvider),
        runNowJob: (CronJob job) async =>
            const CronDispatchResult(ok: true, detail: 'sent'),
        readStandby: () => true,
        now: () => now,
      );
    }

    tearDown(() => container.dispose());

    test('list reports master, standby and the job rows', () async {
      boot(
        seed: CronState(
          jobs: <CronJob>[
            CronJob(
              id: 'j1',
              name: 'Weather',
              expression: '0 7 * * *',
              action: CronActionKind.chat,
              chatSessionId: 'sess-1',
              createdAtMs: 0,
              nextRunAtMs: DateTime(2026, 1, 15, 7).millisecondsSinceEpoch,
            ),
          ],
        ),
      );
      final Map<String, dynamic> out = await logic.list();
      expect(out['ok'], isTrue);
      expect(out['master'], isTrue);
      expect(out['standby'], isTrue);
      expect(out['jobs'], isA<List<dynamic>>());
      final Map<String, dynamic> row =
          (out['jobs'] as List<dynamic>).first as Map<String, dynamic>;
      expect(row['name'], 'Weather');
      expect(row['action'], 'chat');
      expect(row['chatSessionId'], 'sess-1');
      expect(row['nextRunAt'], '2026-01-15 07:00');
    });

    test(
      'create: a chat action defaults its target to the CALLING chat',
      () async {
        boot();
        final Map<String, dynamic> out = await logic.create(<String, dynamic>{
          'name': 'morning-weather',
          'expression': '0 7 * * *',
          'action': 'chat',
          'prompt': 'give me the weather',
        }, 'sess-1');
        expect(out['ok'], isTrue);
        expect(out['replaced'], isFalse);
        final CronJob job = container.read(cronJobsProvider).jobs.single;
        expect(job.chatSessionId, 'sess-1');
        expect(job.agentPrompt, 'give me the weather');
        expect(job.enabled, isTrue);
        // nextRun re-anchored by the controller from the fixed clock.
        expect(
          job.nextRunAtMs,
          DateTime(2026, 1, 15, 7).millisecondsSinceEpoch,
        );
      },
    );

    test(
      'create: an explicit empty chatSessionId asks for a new chat per fire',
      () async {
        boot();
        final Map<String, dynamic> out = await logic.create(<String, dynamic>{
          'expression': '@daily',
          'action': 'chat',
          'prompt': 'summarize the news',
          'chatSessionId': '',
        }, 'sess-1');
        expect(out['ok'], isTrue);
        final CronJob job = container.read(cronJobsProvider).jobs.single;
        expect(job.chatSessionId, isEmpty);
        expect(out['name'], isNotEmpty); // derived name
      },
    );

    test(
      'create: an invalid expression is an honest error, nothing saved',
      () async {
        boot();
        final Map<String, dynamic> out = await logic.create(<String, dynamic>{
          'expression': 'not cron',
          'prompt': 'x',
        }, 'sess-1');
        expect(out['ok'], isFalse);
        expect(out['error'], contains('invalid expression'));
        expect(container.read(cronJobsProvider).jobs, isEmpty);
      },
    );

    test('create: the same explicit name REPLACES the job (id kept)', () async {
      boot(
        seed: CronState(
          jobs: <CronJob>[
            CronJob(
              id: 'stable-id',
              name: 'digest',
              expression: '@daily',
              action: CronActionKind.notification,
              createdAtMs: 42,
            ),
          ],
        ),
      );
      final Map<String, dynamic> out = await logic.create(<String, dynamic>{
        'name': 'digest',
        'expression': '@weekly',
        'action': 'agent',
        'prompt': 'weekly digest',
      }, 'sess-9');
      expect(out['ok'], isTrue);
      expect(out['replaced'], isTrue);
      final CronJob job = container.read(cronJobsProvider).jobs.single;
      expect(job.id, 'stable-id');
      expect(job.expression, '@weekly');
      expect(job.action, CronActionKind.agent);
      expect(job.createdAtMs, 42);
    });

    test(
      'create: a notification action fills an empty body from the prompt',
      () async {
        boot();
        final Map<String, dynamic> out = await logic.create(<String, dynamic>{
          'name': 'ping',
          'expression': '0 9 * * *',
          'action': 'notification',
          'prompt': 'stand up and stretch',
        }, 'sess-1');
        expect(out['ok'], isTrue);
        final CronJob job = container.read(cronJobsProvider).jobs.single;
        expect(job.action, CronActionKind.notification);
        expect(job.notifText, 'stand up and stretch');
        // Notifications never carry a chat target.
        expect(job.chatSessionId, isEmpty);
      },
    );

    test(
      'toggle/setMaster/remove resolve by id or name; unknown is honest',
      () async {
        boot(
          seed: CronState(
            jobs: <CronJob>[
              CronJob(
                id: 'j1',
                name: 'Weather',
                expression: '@daily',
                createdAtMs: 0,
              ),
            ],
          ),
        );
        // by name…
        expect((await logic.toggle('Weather', false))['ok'], isTrue);
        expect(container.read(cronJobsProvider).jobs.single.enabled, isFalse);
        // by id…
        expect((await logic.toggle('j1', true))['ok'], isTrue);
        expect(container.read(cronJobsProvider).jobs.single.enabled, isTrue);
        // unknown…
        final Map<String, dynamic> missing = await logic.toggle('ghost', false);
        expect(missing['ok'], isFalse);
        expect(missing['error'], contains('ghost'));
        // master…
        expect((await logic.setMaster(false))['master'], isFalse);
        expect(container.read(cronJobsProvider).enabled, isFalse);
        // remove…
        final Map<String, dynamic> removed = await logic.remove('Weather');
        expect(removed['deleted'], 'Weather');
        expect(container.read(cronJobsProvider).jobs, isEmpty);
      },
    );

    test('runNow probes through the scheduler callback', () async {
      boot(
        seed: CronState(
          jobs: <CronJob>[
            CronJob(
              id: 'j1',
              name: 'Ping',
              expression: '@hourly',
              createdAtMs: 0,
            ),
          ],
        ),
      );
      final Map<String, dynamic> out = await logic.runNow('Ping');
      expect(out['ok'], isTrue);
      expect(out['detail'], 'sent');
      expect(out['name'], 'Ping');
    });
  });

  group('cron tools (executor half)', () {
    ToolExecutor build({CronControlBridge? bridge, bool automation = true}) {
      return ToolExecutor(
        browser: ScriptedBrowserAutomation('unused', writeScreenshot: false),
        resolveBaseDir: (_) async => Directory.systemTemp,
        isAutomationEnabled: () => automation,
        cron: bridge,
      );
    }

    test('cron_list JSON-encodes the bridge overview', () async {
      final CronControlBridge bridge = CronControlBridge(
        list: () async => <String, dynamic>{
          'ok': true,
          'master': true,
          'jobs': <Map<String, dynamic>>[
            <String, dynamic>{'name': 'a'},
            <String, dynamic>{'name': 'b'},
          ],
        },
        create: (_, _) async => <String, dynamic>{'ok': true},
        toggle: (_, _) async => <String, dynamic>{'ok': true},
        setMaster: (_) async => <String, dynamic>{'ok': true},
        remove: (_) async => <String, dynamic>{'ok': true},
        runNow: (_) async => <String, dynamic>{'ok': true},
      );
      final ToolResult result = await build(bridge: bridge)
          .execute('cron_list', <String, dynamic>{}, sessionId: 's');
      expect(result.ok, isTrue);
      expect(result.displayText, 'cron: 2 jobs');
      expect(result.llmOutput, contains('"master":true'));
    });

    test('cron_create: missing expression is an honest refusal', () async {
      final ToolResult result = await build(bridge: _okBridge()).execute(
        'cron_create',
        <String, dynamic>{'prompt': 'x'},
        sessionId: 's',
      );
      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('expression'));
    });

    test(
      'cron_create: unknown action and missing prompt are refused',
      () async {
        final ToolExecutor executor = build(bridge: _okBridge());
        final ToolResult badAction = await executor.execute(
          'cron_create',
          <String, dynamic>{'expression': '@daily', 'action': 'telegram'},
          sessionId: 's',
        );
        expect(badAction.ok, isFalse);
        expect(badAction.llmOutput, contains('telegram jobs are edited'));
        final ToolResult noPrompt = await executor.execute(
          'cron_create',
          <String, dynamic>{'expression': '@daily', 'action': 'agent'},
          sessionId: 's',
        );
        expect(noPrompt.ok, isFalse);
        expect(noPrompt.llmOutput, contains('prompt'));
      },
    );

    test(
      'cron_create forwards the spec + CALLING session to the bridge',
      () async {
        Map<String, dynamic>? seenSpec;
        String? seenSession;
        final CronControlBridge bridge = CronControlBridge(
          list: () async => <String, dynamic>{'ok': true},
          create: (spec, sessionId) async {
            seenSpec = spec;
            seenSession = sessionId;
            return <String, dynamic>{'ok': true, 'name': 'daily-digest'};
          },
          toggle: (_, _) async => <String, dynamic>{'ok': true},
          setMaster: (_) async => <String, dynamic>{'ok': true},
          remove: (_) async => <String, dynamic>{'ok': true},
          runNow: (_) async => <String, dynamic>{'ok': true},
        );
        final ToolResult result = await build(bridge: bridge)
            .execute('cron_create', <String, dynamic>{
              'name': 'daily-digest',
              'expression': '@daily',
              'prompt': 'summarize',
            }, sessionId: 'sess-7');
        expect(result.ok, isTrue);
        expect(result.displayText, 'cron +daily-digest');
        expect(seenSession, 'sess-7');
        expect(seenSpec!['expression'], '@daily');
        // chatSessionId stays null (omitted) — "the calling chat" semantics
        // are resolved store-side, not in the executor.
        expect(seenSpec!['chatSessionId'], isNull);
      },
    );

    test('cron_toggle: the master switch and validation', () async {
      bool? masterSeen;
      final CronControlBridge bridge = CronControlBridge(
        list: () async => <String, dynamic>{'ok': true},
        create: (_, _) async => <String, dynamic>{'ok': true},
        toggle: (idOrName, enabled) async => <String, dynamic>{
          'ok': true,
          'name': idOrName,
          'enabled': enabled,
        },
        setMaster: (enabled) async {
          masterSeen = enabled;
          return <String, dynamic>{'ok': true, 'master': enabled};
        },
        remove: (_) async => <String, dynamic>{'ok': true},
        runNow: (_) async => <String, dynamic>{'ok': true},
      );
      final ToolExecutor executor = build(bridge: bridge);

      final ToolResult master = await executor.execute(
        'cron_toggle',
        <String, dynamic>{'master': true, 'enabled': true},
        sessionId: 's',
      );
      expect(master.ok, isTrue);
      expect(masterSeen, isTrue);

      final ToolResult noEnabled = await executor.execute(
        'cron_toggle',
        <String, dynamic>{'name': 'x'},
        sessionId: 's',
      );
      expect(noEnabled.ok, isFalse);
      expect(noEnabled.llmOutput, contains('enabled'));

      final ToolResult job = await executor.execute(
        'cron_toggle',
        <String, dynamic>{'name': 'Weather', 'enabled': false},
        sessionId: 's',
      );
      expect(job.ok, isTrue);
      expect(job.displayText, 'cron: Weather false');
    });

    test('cron_delete / cron_run_now refuse empty targets', () async {
      final ToolExecutor executor = build(bridge: _okBridge());
      final ToolResult del = await executor.execute(
        'cron_delete',
        <String, dynamic>{},
        sessionId: 's',
      );
      expect(del.ok, isFalse);
      final ToolResult run = await executor.execute(
        'cron_run_now',
        <String, dynamic>{},
        sessionId: 's',
      );
      expect(run.ok, isFalse);
    });

    test(
      'no bridge answers with an honest unavailable; automation off refuses',
      () async {
        final ToolResult unavailable = await build().execute(
          'cron_create',
          <String, dynamic>{'expression': '@daily'},
          sessionId: 's',
        );
        expect(unavailable.ok, isFalse);
        expect(unavailable.llmOutput, contains('unavailable in this build'));

        final ToolResult off =
            await build(bridge: _okBridge(), automation: false).execute(
              'cron_create',
              <String, dynamic>{'expression': '@daily'},
              sessionId: 's',
            );
        expect(off.ok, isFalse);
        expect(off.llmOutput, contains('disabled in Settings'));
      },
    );
  });
}

CronControlBridge _okBridge() => CronControlBridge(
  list: () async => <String, dynamic>{'ok': true},
  create: (_, _) async => <String, dynamic>{'ok': true},
  toggle: (_, _) async => <String, dynamic>{'ok': true},
  setMaster: (_) async => <String, dynamic>{'ok': true},
  remove: (_) async => <String, dynamic>{'ok': true},
  runNow: (_) async => <String, dynamic>{'ok': true},
);
