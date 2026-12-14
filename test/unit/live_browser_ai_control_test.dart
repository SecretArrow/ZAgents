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

  group('markAgentActivity (the live-context activity hook)', () {
    test(
      'while the screen is closed: hands the wheel to the AI so the '
      'user opening the browser lands on the page the agent drives',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);
        final LiveBrowserController controller = c.read(
          liveBrowserProvider.notifier,
        );

        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
        controller.markAgentActivity();
        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
        expect(c.read(liveBrowserProvider).attached, isFalse);
      },
    );

    test('is a no-op when the AI already holds the wheel', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      controller.setMode(LiveBrowserMode.agent);

      controller.markAgentActivity();

      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
    });

    test('never overrides the explicit switch while the screen is open '
        '(a user who is manually browsing keeps the gate)', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      await controller.attach('sess-1');
      // The user flipped to You and is browsing manually.
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);

      controller.markAgentActivity();

      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    });

    test('detach keeps the wheel: an agent-driven session survives the '
        'screen close, so a reopen spectates instead of refusing', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      controller.markAgentActivity(); // headless agent work
      await controller.attach('sess-1'); // the user opens the screen
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);

      await controller.detach('https://working.example.com');

      final LiveBrowserState state = c.read(liveBrowserProvider);
      expect(state.attached, isFalse);
      expect(state.mode, LiveBrowserMode.agent);
    });
  });

  group('describeForModel (the browser_live_status tool path)', () {
    test(
      'closed + no live session yet: honest none state + how to start',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);

        final Map<String, dynamic> status = await c
            .read(liveBrowserProvider.notifier)
            .describeForModel('sess-1');

        expect(status['open'], isFalse);
        expect(status['screen'], 'closed');
        expect(status['mode'], 'user');
        expect(status['live_session'], 'none');
        expect(status['session'], isNull);
        expect(status['hint'], contains('no live session yet'));
        expect(status['hint'], contains('context: "live"'));
      },
    );

    test('closed + headless live session: the row exists and the hint says '
        'the user can watch any time', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      // The headless live session the agent drove: a real registry row.
      automation.contextRegistry.register(
        sessionId: 'sess-1',
        name: 'live',
        persistent: true,
        lastUrl: 'https://agent-work.example.com',
      );
      final ProviderContainer c = container(automation);

      final Map<String, dynamic> status = await c
          .read(liveBrowserProvider.notifier)
          .describeForModel('sess-1');

      expect(status['open'], isFalse);
      expect(status['screen'], 'closed');
      expect(status['live_session'], 'headless');
      expect(status['last_url'], 'https://agent-work.example.com');
      expect(status['hint'], contains('headless'));
      expect(status['hint'], contains('watch'));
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
      // The REAL attachExternalContext registers the chat's live row;
      // the recording double overrides attach, so mirror that here.
      automation.contextRegistry.register(
        sessionId: 'sess-1',
        name: 'live',
        persistent: true,
        lastUrl: 'https://driving.example.com',
      );

      final Map<String, dynamic> status = await controller.describeForModel(
        'sess-1',
      );

      expect(status['open'], isTrue);
      expect(status['screen'], 'open');
      expect(status['mode'], 'agent');
      expect(status['session'], 'sess-1');
      expect(status['live_session'], 'visible');
      expect(status['last_url'], 'https://driving.example.com');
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

    test('a screen attached to ANOTHER chat: honest foreign-screen state '
        'while THIS chat keeps its own headless session', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      automation.contextRegistry.register(
        sessionId: 'sess-2',
        name: 'live',
        persistent: true,
        lastUrl: 'https://other.example.com',
      );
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
      expect(status['screen'], 'open');
      expect(status['session'], 'sess-1');
      expect(status['hint'], contains('context: "live"'));

      final Map<String, dynamic> foreign = await controller.describeForModel(
        'sess-2',
      );
      expect(foreign['screen'], 'open in another chat');
      expect(foreign['live_session'], 'headless');
      expect(foreign['hint'], contains('ANOTHER chat'));
    });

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
      'take with the screen closed: holds the wheel of the headless live '
      'session so the user opening the browser watches the AI work',
      () async {
        final _RecordingContextualAutomation automation =
            _RecordingContextualAutomation(tempDir);
        final ProviderContainer c = container(automation);

        final Map<String, dynamic> result = await c
            .read(liveBrowserProvider.notifier)
            .controlForModel('sess-1', take: true);

        expect(result['ok'], isTrue);
        expect(result['mode'], 'agent');
        expect(result['screen'], 'closed');
        expect(result['hint'], contains('headless'));
        expect(result['hint'], contains('watch'));
        expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.agent);
      },
    );

    test('release with the screen closed: the user drives the moment they '
        'open the screen', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);
      final LiveBrowserController controller = c.read(
        liveBrowserProvider.notifier,
      );
      controller.setMode(LiveBrowserMode.agent);

      final Map<String, dynamic> result = await controller.controlForModel(
        'sess-1',
        take: false,
      );

      expect(result['ok'], isTrue);
      expect(result['mode'], 'user');
      expect(result['screen'], 'closed');
      expect(result['hint'], contains('THEY drive'));
      expect(c.read(liveBrowserProvider).mode, LiveBrowserMode.user);
    });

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
        expect(result['screen'], 'open');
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

    test('another chat session is refused while its screen is open', () async {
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

    test('an empty session id is refused', () async {
      final _RecordingContextualAutomation automation =
          _RecordingContextualAutomation(tempDir);
      final ProviderContainer c = container(automation);

      final Map<String, dynamic> result = await c
          .read(liveBrowserProvider.notifier)
          .controlForModel('', take: true);

      expect(result['ok'], isFalse);
      expect(result['error'], contains('no chat session'));
    });
  });

  group('the LiveBrowserBridge di adapter contract', () {
    test('the bridge signatures match the controller API (compile-level '
        'pin: di wires markActive/status/control onto the controller)', () {
      const LiveBrowserBridge bridge = LiveBrowserBridge(
        markActive: _fakeMarkActive,
        status: _fakeStatus,
        control: _fakeControl,
      );
      expect(bridge.markActive, isNotNull);
      expect(bridge.status, isNotNull);
      expect(bridge.control, isNotNull);
    });
  });
}

Future<void> _fakeMarkActive(String sessionId) async {}

Future<Map<String, dynamic>> _fakeStatus(String sessionId) async =>
    <String, dynamic>{
      'open': false,
      'screen': 'closed',
      'mode': 'user',
      'live_session': 'none',
    };

Future<Map<String, dynamic>> _fakeControl(
  String sessionId, {
  required bool take,
}) async => <String, dynamic>{'ok': true, 'mode': take ? 'agent' : 'user'};
