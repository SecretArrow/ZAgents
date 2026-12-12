import 'dart:async' show unawaited;
import 'dart:convert' show jsonEncode;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/main.dart';
import 'package:zagents/models/models.dart' show AppSettings, ProviderPreset;
import 'package:zagents/services/opencode_task_model.dart';
import 'package:zagents/services/opencode_task_repository.dart';
import 'package:zagents/ui/screens/opencode_tasks_screen.dart';

import '../../test/support/test_doubles.dart';

/// v1.57.0 — OpenCode Serve TASKS manager widget tests (offline).
///
/// The screen is pushed DIRECTLY on the app navigator (a
/// MaterialPageRoute over the cron_jobs_screen_test.dart harness:
/// testOverrides + the real ZAgentsApp), with the repository pre-seeded
/// by injecting the persisted JSON under OpenCodeTaskRepository.kPrefsKey
/// into the process-global SharedPreferences mock BEFORE pumping — the
/// screen's initState decodes that exact store.
///
/// initState also fires a REAL OpenCodeVmClient probe at
/// http://127.0.0.1:4096/api/info; nothing listens there in the test
/// environment, so the connect is refused. Native IO completion is only
/// delivered outside the FakeAsync zone (the same constraint
/// settings_test.dart documents for its skills route), so each boot is
/// followed by a bounded runAsync drain that walks the probe to its
/// error branch and leaves the connection card on its offline line.
/// Run/approve/deny buttons are asserted PRESENT but never tapped —
/// tapping them would start real HTTP runs.

/// Fixed stamps — explicit DateTime constants (never DateTime.now) so
/// every seeded row round-trips deterministically through the store.
final DateTime _t0 = DateTime(2026, 2, 1, 9, 30);
final DateTime _t1 = DateTime(2026, 2, 1, 10, 2);
final DateTime _t2 = DateTime(2026, 2, 2, 11, 45);

/// Terminal row: three journal lines (info + TOOL + info), two
/// artifacts, full timestamp set.
OpenCodeTaskRecord _completedTask() {
  return OpenCodeTaskRecord(
    id: 'task-done',
    objective: 'Ship the reporting module',
    conversationKey: 'task-task-done',
    sessionId: 'ses_done',
    status: OpenCodeTaskStatus.completed,
    maxSteps: 8,
    completedSteps: 6,
    logs: <OpenCodeTaskLogEntry>[
      OpenCodeTaskLogEntry(
        level: OpenCodeTaskLogLevel.info,
        message: 'objective accepted',
        at: _t0,
      ),
      OpenCodeTaskLogEntry(
        level: OpenCodeTaskLogLevel.tool,
        message: 'bash: generated report.md',
        at: _t1,
      ),
      OpenCodeTaskLogEntry(
        level: OpenCodeTaskLogLevel.info,
        message: 'ZAGENTS-COMPLETE: shipped the module',
        at: _t2,
      ),
    ],
    artifacts: <String>['/vm/out/report.md', '/vm/out/data.csv'],
    createdAt: _t0,
    updatedAt: _t2,
    startedAt: _t0,
    finishedAt: _t2,
  );
}

/// Row paused on a consequential action awaiting the user's decision.
OpenCodeTaskRecord _approvalTask() {
  return OpenCodeTaskRecord(
    id: 'task-approval',
    objective: 'Email the weekly digest',
    conversationKey: 'task-task-approval',
    status: OpenCodeTaskStatus.awaitingApproval,
    maxSteps: 5,
    completedSteps: 2,
    approval: const OpenCodeApprovalRequest(
      action: 'send the digest email',
      consequences: 'the email cannot be unsent',
    ),
    createdAt: _t0,
    updatedAt: _t1,
  );
}

/// Never started: the default pending row.
OpenCodeTaskRecord _pendingTask() {
  return OpenCodeTaskRecord(
    id: 'task-pending',
    objective: 'Draft the roadmap page',
    conversationKey: 'task-task-pending',
    createdAt: _t0,
  );
}

/// Replaces the process-global SharedPreferences mock with a store
/// holding exactly [records] under [OpenCodeTaskRepository.kPrefsKey]
/// — the persisted shape the repository decodes at boot. Must run
/// BEFORE the screen is pumped: the mock is process-global and the
/// repository reads it inside initState's boot chain.
void _seedTasks(List<OpenCodeTaskRecord> records) {
  SharedPreferences.setMockInitialValues(<String, Object>{
    OpenCodeTaskRepository.kPrefsKey: jsonEncode(<String, dynamic>{
      for (final OpenCodeTaskRecord r in records) r.id: r.toJson(),
    }),
  });
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_oc_tasks');
    // Reset the process-global prefs mock; every test re-seeds the
    // rows it needs before the screen boots.
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  /// The settle cadence used across this file (same constants as
  /// cron_jobs_screen_test.dart).
  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 15),
  );

  /// The tasks screen's own scrollable — scoped because the home
  /// shell under the pushed route keeps scrollables of its own.
  Finder tasksScrollable() => find
      .descendant(
        of: find.byType(OpenCodeTasksScreen),
        matching: find.byType(Scrollable),
      )
      .first;

  /// One task card finder by row id.
  Finder taskCard(String id) => find.byKey(Key('opencode-task-card-$id'));

  /// Card action button finder by row id + action ('run', 'approve',
  /// 'deny', 'delete'); skipOffstage false also covers never-built
  /// lazy items for the ABSENCE assertions.
  Finder taskBtn(String id, String action, {bool skipOffstage = true}) {
    return find.byKey(
      Key('opencode-task-$action-btn-$id'),
      skipOffstage: skipOffstage,
    );
  }

  /// Drags the tasks list until [key] is built and visible (same lazy
  /// ListView caveat as cron_jobs_screen_test.dart's scrollToKey).
  Future<void> scrollToKey(WidgetTester tester, Key key) async {
    await tester.scrollUntilVisible(
      find.byKey(key),
      200,
      scrollable: tasksScrollable(),
    );
    await settle(tester);
  }

  /// The connection card stops spinning only once the boot probe has
  /// settled; while it spins a plain pumpAndSettle would time out on
  /// the endless frame schedule.
  bool connectionSpinning() => find
      .descendant(
        of: find.byKey(const Key('opencode-connection-card')),
        matching: find.byType(CircularProgressIndicator),
      )
      .evaluate()
      .isNotEmpty;

  /// Walks the screen's REAL connection probe to completion: drains
  /// the real event loop (bounded, settings_test.dart's skills-route
  /// pattern) so the refused connect to 127.0.0.1:4096 is delivered,
  /// rendering the offline card. A settings set without an OpenCode
  /// Serve preset never probes — the drain degrades to a settle.
  Future<void> drainConnectionProbe(WidgetTester tester) async {
    int guard = 0;
    while (connectionSpinning() && guard++ < 100) {
      await tester.runAsync<void>(
        () async => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await settle(tester);
  }

  /// Boots the app with the cron harness wrapper (testOverrides + the
  /// real ZAgentsApp) and pushes the tasks screen DIRECTLY onto the
  /// app navigator, then drains the boot probe. [settings] defaults
  /// to AppSettings() — the default preset list where 'OpenCode Serve'
  /// comes first with its http://127.0.0.1:4096 base URL.
  Future<void> openTasksScreen(
    WidgetTester tester, {
    AppSettings? settings,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          ...testOverrides(dir: tempDir, settings: settings),
        ],
        child: const ZAgentsApp(),
      ),
    );
    await tester.pump();
    final NavigatorState navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (BuildContext context) => const OpenCodeTasksScreen(),
        ),
      ),
    );
    await tester.pump();
    await drainConnectionProbe(tester);
    expect(find.byType(OpenCodeTasksScreen), findsOneWidget);
  }

  testWidgets('renders every seeded card with chips and step counts', (
    WidgetTester tester,
  ) async {
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    await openTasksScreen(tester);

    // All three seeded rows render as cards (repo lists newest first).
    expect(taskCard('task-done'), findsOneWidget);
    expect(taskCard('task-approval'), findsOneWidget);
    expect(taskCard('task-pending'), findsOneWidget);
    // Status chips carry the l10n status names.
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Awaiting approval'), findsOneWidget);
    expect(find.text('Pending'), findsOneWidget);
    // Step progress 'x/max' per card.
    expect(find.text('steps 6/8'), findsOneWidget);
    expect(find.text('steps 2/5'), findsOneWidget);
    expect(find.text('steps 0/8'), findsOneWidget);
    // Objectives render on the collapsed cards.
    expect(find.text('Ship the reporting module'), findsOneWidget);
    expect(find.text('Email the weekly digest'), findsOneWidget);
    expect(find.text('Draft the roadmap page'), findsOneWidget);
  });

  testWidgets('expanding a completed card shows journal and artifacts', (
    WidgetTester tester,
  ) async {
    // The whole 3-card list otherwise barely exceeds the default
    // 600px-tall surface, leaving the list with no scroll extent: the
    // artifact section below the fold would never be built and no
    // amount of dragging could reveal it. A taller surface keeps the
    // entire expanded card on screen instead.
    await tester.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    await openTasksScreen(tester);

    // Tap the card itself to expand it.
    await scrollToKey(tester, const Key('opencode-task-card-task-done'));
    await tester.tap(taskCard('task-done'));
    await settle(tester);

    // The journal renders every seeded line, tool level included.
    expect(find.text('[info] objective accepted'), findsOneWidget);
    expect(find.text('[tool] bash: generated report.md'), findsOneWidget);
    expect(
      find.text('[info] ZAGENTS-COMPLETE: shipped the module'),
      findsOneWidget,
    );
    // The two seeded artifacts render as index-keyed chips whose
    // labels are the artifact basenames.
    await scrollToKey(tester, const Key('opencode-task-artifact-0'));
    expect(find.byKey(const Key('opencode-task-artifact-0')), findsOneWidget);
    expect(find.byKey(const Key('opencode-task-artifact-1')), findsOneWidget);
    expect(find.text('report.md'), findsOneWidget);
    expect(find.text('data.csv'), findsOneWidget);
  });

  testWidgets('each status exposes only its own lifecycle actions', (
    WidgetTester tester,
  ) async {
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    await openTasksScreen(tester);

    // awaitingApproval: approve + deny, never run, never delete.
    await scrollToKey(tester, const Key('opencode-task-card-task-approval'));
    await tester.tap(taskCard('task-approval'));
    await settle(tester);
    await scrollToKey(
      tester,
      const Key('opencode-task-approve-btn-task-approval'),
    );
    expect(taskBtn('task-approval', 'approve'), findsOneWidget);
    expect(taskBtn('task-approval', 'deny'), findsOneWidget);
    expect(taskBtn('task-approval', 'run', skipOffstage: false), findsNothing);
    expect(
      taskBtn('task-approval', 'delete', skipOffstage: false),
      findsNothing,
    );

    // pending: run only.
    await scrollToKey(tester, const Key('opencode-task-card-task-pending'));
    await tester.tap(taskCard('task-pending'));
    await settle(tester);
    await scrollToKey(tester, const Key('opencode-task-run-btn-task-pending'));
    expect(taskBtn('task-pending', 'run'), findsOneWidget);
    expect(
      taskBtn('task-pending', 'approve', skipOffstage: false),
      findsNothing,
    );
    expect(taskBtn('task-pending', 'deny', skipOffstage: false), findsNothing);
    expect(
      taskBtn('task-pending', 'delete', skipOffstage: false),
      findsNothing,
    );

    // completed (terminal): delete only — run/approve/deny absent.
    await scrollToKey(tester, const Key('opencode-task-card-task-done'));
    await tester.tap(taskCard('task-done'));
    await settle(tester);
    await scrollToKey(tester, const Key('opencode-task-delete-btn-task-done'));
    expect(taskBtn('task-done', 'delete'), findsOneWidget);
    expect(taskBtn('task-done', 'run', skipOffstage: false), findsNothing);
    expect(taskBtn('task-done', 'approve', skipOffstage: false), findsNothing);
    expect(taskBtn('task-done', 'deny', skipOffstage: false), findsNothing);
  });

  testWidgets('delete drops the row from the screen AND the store', (
    WidgetTester tester,
  ) async {
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    await openTasksScreen(tester);

    // Expand the terminal row to reach its delete button.
    await scrollToKey(tester, const Key('opencode-task-card-task-done'));
    await tester.tap(taskCard('task-done'));
    await settle(tester);
    await scrollToKey(tester, const Key('opencode-task-delete-btn-task-done'));
    await tester.tap(taskBtn('task-done', 'delete'));
    await settle(tester);

    // The card is gone from the screen…
    expect(taskCard('task-done'), findsNothing);
    // …and the row is gone from the persisted store: a FRESH
    // repository view re-reads the mock prefs the removal wrote.
    final OpenCodeTaskRepository fresh = await OpenCodeTaskRepository.create();
    final List<OpenCodeTaskRecord> rows = await fresh.list();
    final List<String> ids = <String>[
      for (final OpenCodeTaskRecord row in rows) row.id,
    ];
    expect(ids, isNot(contains('task-done')));
    // The untouched rows survive the removal.
    expect(ids, containsAll(<String>['task-approval', 'task-pending']));
  });

  testWidgets('no OpenCode Serve preset shows the setup card instead', (
    WidgetTester tester,
  ) async {
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    // Settings whose presets carry no opencodeServe-engine row.
    await openTasksScreen(
      tester,
      settings: AppSettings(
        presets: <ProviderPreset>[
          const ProviderPreset(
            id: 'p-openrouter',
            name: 'OpenRouter',
            baseUrl: 'https://openrouter.ai/api/v1',
          ),
        ],
      ),
    );

    expect(find.byKey(const Key('opencode-setup-card')), findsOneWidget);
    expect(
      find.byKey(const Key('opencode-connection-card'), skipOffstage: false),
      findsNothing,
    );
    // The seeded tasks still render below the setup card.
    expect(taskCard('task-done'), findsOneWidget);
  });

  testWidgets('offline boot settles the connection card on its error line', (
    WidgetTester tester,
  ) async {
    _seedTasks(<OpenCodeTaskRecord>[
      _completedTask(),
      _approvalTask(),
      _pendingTask(),
    ]);
    // Default settings: 'OpenCode Serve' preset present → the screen
    // probes http://127.0.0.1:4096/api/info and the socket is refused
    // in the test environment.
    await openTasksScreen(tester);

    // The probe already resolved during the bounded drain: the card
    // settled on the offline line with the transport error class as
    // its subtitle. Accept either spelling — never over-assert WHICH
    // error class the platform produced.
    final bool offlineLine = find.text('Offline').evaluate().isNotEmpty;
    final bool errorLine = find
        .textContaining('Exception')
        .evaluate()
        .isNotEmpty;
    expect(offlineLine || errorLine, isTrue);
  });
}
