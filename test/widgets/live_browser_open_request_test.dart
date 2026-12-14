import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/main.dart';
import 'package:zagents/services/browser_automation.dart';
import 'package:zagents/services/browser_session_isolation.dart';
import 'package:zagents/services/live_browser_bridge.dart';
import 'package:zagents/services/live_browser_controller.dart';
import 'package:zagents/ui/screens/browser_screen.dart';

import '../support/test_doubles.dart';

/// No-op cookie gateway for the recording automation below (its attach /
/// detach are overridden, so the jar is never touched anyway).
class _NoopCookieGateway implements CookieGateway {
  const _NoopCookieGateway();

  @override
  Future<Map<String, String>> readForUrl(String url) async =>
      const <String, String>{};

  @override
  Future<void> clearAll() async {}

  @override
  Future<void> writeForUrl(String url, Map<String, String> cookies) async {}

  @override
  Future<void> deleteForUrl(String url, {Set<String>? names}) async {}
}

/// Recording stand-in for the multi-context engine (same harness trick as
/// browser_screen_test.dart). This suite pins the SHELL side of the
/// v1.63.0 AI open: the HomeShell listener must push the visible Live
/// Browser screen when the controller emits an open request. The attach
/// is scripted to FAIL here on purpose — the pushed screen then renders
/// its attach-error card instead of a platform WebView, which no widget
/// test can host anyway. The success path (push → attach → waiter ok) is
/// pinned at the controller level in live_browser_ai_control_test.dart.
class _RecordingContextualAutomation extends ContextualBrowserAutomation {
  _RecordingContextualAutomation(Directory dir)
    : super(
        makeInner: () => ScriptedBrowserAutomation(
          '${dir.path}${Platform.pathSeparator}shots',
          writeScreenshot: false,
        ),
        store: BrowserStateStore(rootFor: (String? sessionId) async => dir),
        cookies: const _NoopCookieGateway(),
      );

  /// When set, attachExternalContext throws this instead of replying.
  Object? attachFailure;

  @override
  Future<Map<String, dynamic>> attachExternalContext({
    required String name,
    required String sessionId,
    required BrowserAutomation engine,
  }) async {
    if (attachFailure != null) throw attachFailure!;
    return <String, dynamic>{
      'name': name,
      'label': name,
      'persistent': true,
      'lastUrl': '',
      'lastUsedAt': '',
      'originCount': 0,
    };
  }

  @override
  Future<bool> detachExternalContext({
    required String name,
    required String sessionId,
    String? lastUrl,
  }) async => true;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('live_shell_open_test');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  testWidgets('an AI open request (browser_live_open) pushes the visible '
      'Live Browser screen over the shell and tells the user', (
    WidgetTester tester,
  ) async {
    final _RecordingContextualAutomation automation =
        _RecordingContextualAutomation(tempDir)
          ..attachFailure = StateError('no engine in widget tests');
    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[
        ...testOverrides(dir: tempDir),
        browserAutomationProvider.overrideWithValue(automation),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ZAgentsApp(),
      ),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );

    // The agent calls browser_live_open for the chat it is running in.
    final LiveBrowserController controller = container.read(
      liveBrowserProvider.notifier,
    );
    final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
      'sess-ai',
    );
    // A frame is enough for the shell's listener: it consumes the
    // request, pushes the route and shows the honest SnackBar. The wheel
    // has already flipped to the AI. flutter_riverpod delivers widget
    // ref.listen callbacks post-frame, so the pushed route's content
    // builds on the second pump.
    await tester.pump();
    expect(container.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
    // The request was consumed exactly once (never re-pushed on rebuilds).
    expect(container.read(liveBrowserOpenRequestProvider), isNull);
    await tester.pump();

    // The visible screen is on top of the shell...
    expect(find.byType(LiveBrowserScreen), findsOneWidget);
    // ...the user was told WHO opened it...
    expect(
      find.text(const AppStringsEn().liveBrowserOpenedByAgent),
      findsOneWidget,
    );

    // Settle: the (scripted-failing) attach resolves the tool's waiter
    // honestly and the screen shows its retry card — the AI's open did
    // not wedge, and the wheel went back to the user with the failure.
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    final LiveBrowserOpenOutcome outcome = await pending;
    expect(outcome.ok, isFalse);
    expect(outcome.error, contains('live browser attach failed'));
    expect(container.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    expect(find.byKey(const Key('live-browser-attach-error')), findsOneWidget);
  });
}
