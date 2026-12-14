import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/di.dart';
import 'package:zagents/services/browser_automation.dart';
import 'package:zagents/services/browser_session_isolation.dart';
import 'package:zagents/services/live_browser_bridge.dart';
import 'package:zagents/services/live_browser_controller.dart';
import 'package:zagents/services/settings_repository.dart';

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

/// Recording stand-in for the multi-context engine: the REAL
/// [ContextualBrowserAutomation] constructor (fake inner engines + a
/// temp-dir store + a no-op cookie gateway) with the v1.54.0 external
/// attach/detach surface overridden to record the service's calls and
/// reply with a scriptable info map. Same harness trick as
/// live_browser_controller_test.dart — copied because the doubles there
/// are private.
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

  /// What attachExternalContext reports (same shape as
  /// browser_context_list rows).
  Map<String, dynamic> info = <String, dynamic>{
    'name': 'live',
    'label': 'live',
    'persistent': true,
    'lastUrl': '',
    'lastUsedAt': '',
    'originCount': 0,
  };

  /// When set, attachExternalContext throws this instead of replying.
  Object? attachFailure;

  @override
  Future<Map<String, dynamic>> attachExternalContext({
    required String name,
    required String sessionId,
    required BrowserAutomation engine,
  }) async {
    if (attachFailure != null) {
      throw attachFailure!;
    }
    return info;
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
    tempDir = await Directory.systemTemp.createTemp('live_ai_control_test');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  ProviderContainer container(_RecordingContextualAutomation automation) {
    final ProviderContainer c = ProviderContainer(
      overrides: <Override>[
        settingsRepositoryProvider.overrideWithValue(
          MemorySettingsRepository(),
        ),
        browserAutomationProvider.overrideWithValue(automation),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  group('requestOpen (the browser_live_open tool path)', () {
    test('emits an open request for the shell, takes the wheel and waits '
        'for the attach', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir)
            ..info = <String, dynamic>{
              'name': 'live',
              'persistent': true,
              'lastUrl': 'https://old.example.com',
              'lastUsedAt': '',
              'originCount': 0,
            };
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );

      final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
        'sess-1',
        url: 'https://target.example.com',
      );
      // Before the shell reacts, the request is visible for its listener
      // and the wheel already flipped to the AI.
      final LiveBrowserOpenRequest? request = c.read(
        liveBrowserOpenRequestProvider,
      );
      expect(request, isNotNull);
      expect(request!.sessionId, 'sess-1');
      expect(request.seq, 1);
      expect(request.url, 'https://target.example.com');
      expect(request.takeControl, isTrue);
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
      expect(
        c.read(liveBrowserProvider).requestedUrl,
        'https://target.example.com',
      );

      // The shell pushed the route: the screen attaches — the waiter
      // must resolve exactly now, with the requested first page carried.
      await controller.attach('sess-1');
      final LiveBrowserOpenOutcome outcome = await pending;
      expect(outcome.ok, isTrue);
      expect(outcome.alreadyOpen, isFalse);
      // Attach keeps the AI-requested URL (the screen's first load) and
      // the hibernated restore for a later reopen.
      final LiveBrowserState state = c.read(liveBrowserProvider);
      expect(state.attached, isTrue);
      expect(state.requestedUrl, 'https://target.example.com');
      expect(state.initialUrl, 'https://old.example.com');
    });

    test(
      'take_control=false opens the screen but keeps the user driving',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        final LiveBrowserController controller = c.read(
          liveBrowserProvider.notifier,
        );

        final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
          'sess-1',
          takeControl: false,
        );
        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
        expect(c.read(liveBrowserOpenRequestProvider)!.takeControl, isFalse);
        await controller.attach('sess-1');
        final LiveBrowserOpenOutcome outcome = await pending;
        expect(outcome.ok, isTrue);
        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
      },
    );

    test('a screen already attached to THIS session: no push, control '
        're-applied, alreadyOpen', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');

      final LiveBrowserOpenOutcome outcome = await controller.requestOpen(
        'sess-1',
      );

      expect(outcome.ok, isTrue);
      expect(outcome.alreadyOpen, isTrue);
      expect(c.read(liveBrowserOpenRequestProvider), isNull);
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
    });

    test('a screen attached to ANOTHER chat is refused with an honest '
        'error', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');
      controller.setMode(LiveBrowserMode.agent);

      final LiveBrowserOpenOutcome outcome = await controller.requestOpen(
        'sess-2',
      );

      expect(outcome.ok, isFalse);
      expect(outcome.error, contains('another chat'));
    });

    test('an empty session id never emits a request', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );

      final LiveBrowserOpenOutcome outcome = await controller.requestOpen('');

      expect(outcome.ok, isFalse);
      expect(outcome.error, contains('no chat session'));
      expect(c.read(liveBrowserOpenRequestProvider), isNull);
    });

    test('a failed attach resolves the waiter with the failure (never a '
        'hang) and restores the user mode', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir)
            ..attachFailure = StateError('engine unavailable');
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );

      final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
        'sess-1',
      );
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
      await controller.attach('sess-1');
      final LiveBrowserOpenOutcome outcome = await pending;
      expect(outcome.ok, isFalse);
      expect(outcome.error, contains('live browser attach failed'));
      // The failed open had flipped the wheel to the AI — put it back.
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    });

    test('a shell that never reacts times out honestly and restores the '
        'user mode', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );

      final LiveBrowserOpenOutcome outcome = await controller.requestOpen(
        'sess-1',
        timeout: const Duration(milliseconds: 30),
      );

      expect(outcome.ok, isFalse);
      expect(outcome.error, contains('did not open in time'));
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    });

    test(
      'an attach of a DIFFERENT session must not resolve the waiter',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        final LiveBrowserController controller = c.read(
          liveBrowserProvider.notifier,
        );

        final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
          'sess-1',
          timeout: const Duration(milliseconds: 200),
        );
        // The user manually opened the browser from ANOTHER chat before
        // the shell could react: that attach must leave the waiter waiting.
        await controller.attach('sess-2');
        final LiveBrowserOpenOutcome outcome = await pending;
        expect(outcome.ok, isFalse);
        expect(outcome.error, contains('did not open in time'));
      },
    );

    test('detach clears the AI-requested first page (a later manual '
        'reopen restores the hibernated one)', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir)
            ..info = <String, dynamic>{
              'name': 'live',
              'persistent': true,
              'lastUrl': 'https://hibernated.example.com',
              'lastUsedAt': '',
              'originCount': 0,
            };
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );

      final Future<LiveBrowserOpenOutcome> pending = controller.requestOpen(
        'sess-1',
        url: 'https://target.example.com',
      );
      await controller.attach('sess-1');
      final LiveBrowserOpenOutcome outcome = await pending;
      expect(outcome.ok, isTrue);
      expect(
        c.read(liveBrowserProvider).requestedUrl,
        'https://target.example.com',
      );

      await controller.detach('https://target.example.com/x');

      final LiveBrowserState state = c.read(liveBrowserProvider);
      expect(state.attached, isFalse);
      expect(state.requestedUrl, isEmpty);
      // The mode survives the close; the request does not.
      expect(state.mode, LiveBrowserMode.agent);
    });
  });

  group('describeForModel (the browser_live_status tool path)', () {
    test('closed: honest closed state + headless hint', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);

      final Map<String, dynamic> status = await c
          .read(liveBrowserProvider.notifier)
          .describeForModel('sess-1');

      expect(status['open'], isFalse);
      expect(status['mode'], 'closed');
      expect(status['hint'], contains('browser_live_open'));
      expect(status['hint'], contains('headless'));
    });

    test('attached + agent mode: open, driver agent, live hint', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');
      controller.setMode(LiveBrowserMode.agent);

      final Map<String, dynamic> status = await controller.describeForModel(
        'sess-1',
      );

      expect(status['open'], isTrue);
      expect(status['mode'], 'agent');
      expect(status['session'], 'sess-1');
      expect(status['hint'], contains('context: "live"'));
    });

    test(
      'attached + user mode: the hint points at browser_live_control',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        final LiveBrowserController controller = c.read(
          liveBrowserProvider.notifier,
        );
        await controller.attach('sess-1');
        // Default mode is user — no flip.

        final Map<String, dynamic> status = await controller.describeForModel(
          'sess-1',
        );

        expect(status['open'], isTrue);
        expect(status['mode'], 'user');
        expect(status['hint'], contains('browser_live_control'));
      },
    );

    test(
      'the live context row enriches the snapshot with its last URL',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        // Register the 'live' row like a previous screen instance did
        // (attach registers it in the REAL registry).
        automation.contextRegistry.register(
          sessionId: 'sess-1',
          name: 'live',
          persistent: true,
          lastUrl: 'https://row.example.com',
        );

        final Map<String, dynamic> status = await c
            .read(liveBrowserProvider.notifier)
            .describeForModel('sess-1');

        expect(status['last_url'], 'https://row.example.com');
      },
    );
  });

  group('controlForModel (the browser_live_control tool path)', () {
    test(
      'take: flips the gate open for agent ops on the visible page',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        final LiveBrowserController controller = c.read(
          liveBrowserProvider.notifier,
        );
        await controller.attach('sess-1');

        final Map<String, dynamic> result = await controller.controlForModel(
          'sess-1',
          take: true,
        );

        expect(result['ok'], isTrue);
        expect(result['mode'], 'agent');
        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
      },
    );

    test('release: hands the wheel back to the user', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');
      controller.setMode(LiveBrowserMode.agent);

      final Map<String, dynamic> result = await controller.controlForModel(
        'sess-1',
        take: false,
      );

      expect(result['ok'], isTrue);
      expect(result['mode'], 'user');
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    });

    test(
      'a closed screen is refused with the browser_live_open pointer',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);

        final Map<String, dynamic> result = await c
            .read(liveBrowserProvider.notifier)
            .controlForModel('sess-1', take: true);

        expect(result['ok'], isFalse);
        expect(result['error'], contains('browser_live_open'));
      },
    );

    test('another chat session is refused', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');

      final Map<String, dynamic> result = await controller.controlForModel(
        'sess-2',
        take: true,
      );

      expect(result['ok'], isFalse);
      expect(result['error'], contains('not attached to this chat'));
    });
  });

  group('the LiveBrowserBridge di adapter contract', () {
    test('the bridge signatures match the controller API (compile-level '
        'pin: di wires open/status/control onto the controller)', () {
      const LiveBrowserBridge bridge = LiveBrowserBridge(
        open: _fakeOpen,
        status: _fakeStatus,
        control: _fakeControl,
      );
      expect(bridge.open, isNotNull);
      expect(bridge.status, isNotNull);
      expect(bridge.control, isNotNull);
    });
  });
}

Future<LiveBrowserOpenOutcome> _fakeOpen(
  String sessionId, {
  String? url,
  bool takeControl = true,
}) async => const LiveBrowserOpenOutcome(ok: true);

Future<Map<String, dynamic>> _fakeStatus(String sessionId) async =>
    <String, dynamic>{'open': false, 'mode': 'closed'};

Future<Map<String, dynamic>> _fakeControl(
  String sessionId, {
  required bool take,
}) async => <String, dynamic>{'ok': true, 'mode': take ? 'agent' : 'user'};
