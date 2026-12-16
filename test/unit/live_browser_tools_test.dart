import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/live_browser_bridge.dart';
import 'package:zagents/services/tool_executor.dart';
import 'package:zagents/tools/tool_defs.dart';

import '../support/test_doubles.dart';

/// Scriptable bridge state + the [LiveBrowserBridge] adapter that
/// records calls into it. Kept as a state object + closure adapter
/// because the bridge's members are function-typed FIELDS: a subclass
/// cannot capture `this` in its super initializer list.
class _ScriptedBridge {
  final List<String> markActiveCalls = <String>[];
  final List<String> statusCalls = <String>[];
  final List<(String, bool)> controlCalls = <(String, bool)>[];

  /// When set, markActive throws this — the operation must survive
  /// (best-effort contract).
  Object? markActiveFailure;

  Map<String, dynamic> statusReply = <String, dynamic>{
    'open': true,
    'mode': 'agent',
  };
  Map<String, dynamic> controlReply = <String, dynamic>{
    'ok': true,
    'mode': 'agent',
  };

  LiveBrowserBridge asBridge() => LiveBrowserBridge(
    markActive: (String sessionId) async {
      markActiveCalls.add(sessionId);
      if (markActiveFailure != null) throw markActiveFailure!;
    },
    status: (String sessionId) async {
      statusCalls.add(sessionId);
      return statusReply;
    },
    control: (String sessionId, {required bool take}) async {
      controlCalls.add((sessionId, take));
      return controlReply;
    },
  );
}

void main() {
  ToolExecutor build(_ScriptedBridge? bridge, {bool automation = true}) {
    return ToolExecutor(
      browser: ScriptedBrowserAutomation('unused', writeScreenshot: false),
      resolveBaseDir: (_) async => Directory.systemTemp,
      isAutomationEnabled: () => automation,
      liveBrowser: bridge?.asBridge(),
    );
  }

  group('browser_live_status', () {
    test('returns the bridge snapshot as JSON for the model', () async {
      final _ScriptedBridge bridge = _ScriptedBridge()
        ..statusReply = <String, dynamic>{
          'open': false,
          'screen': 'closed',
          'mode': 'user',
          'live_session': 'headless',
          'hint': 'keep driving headless',
        };
      final ToolResult result = await build(bridge).execute(
        'browser_live_status',
        <String, dynamic>{},
        sessionId: 'sess-1',
      );

      expect(result.ok, isTrue);
      final Map<String, dynamic> decoded =
          jsonDecode(result.llmOutput) as Map<String, dynamic>;
      expect(decoded['open'], isFalse);
      expect(decoded['mode'], 'user');
      expect(decoded['hint'], 'keep driving headless');
      expect(result.displayText, 'live browser: user');
      expect(bridge.statusCalls, <String>['sess-1']);
    });

    test('no bridge / automation disabled degrade honestly', () async {
      final ToolResult noBridge = await build(null).execute(
        'browser_live_status',
        <String, dynamic>{},
        sessionId: 'sess-1',
      );
      expect(noBridge.ok, isFalse);
      expect(noBridge.llmOutput, contains('unavailable in this build'));

      final _ScriptedBridge bridge = _ScriptedBridge();
      final ToolResult disabled = await build(
        bridge,
        automation: false,
      ).execute('browser_live_status', <String, dynamic>{}, sessionId: 's');
      expect(disabled.llmOutput, 'Browser automation is disabled in Settings.');
      expect(bridge.statusCalls, isEmpty);
    });
  });

  group('browser_live_control', () {
    test(
      'take: flips the gate (works with the screen closed too — the '
      'bridge decides, the executor never requires an open screen)',
      () async {
        final _ScriptedBridge bridge = _ScriptedBridge()
          ..controlReply = <String, dynamic>{
            'ok': true,
            'mode': 'agent',
            'screen': 'closed',
            'hint': 'you hold the wheel of the headless live session',
          };
        final ToolResult result = await build(bridge).execute(
          'browser_live_control',
          <String, dynamic>{'action': 'take'},
          sessionId: 'sess-1',
        );

        expect(result.ok, isTrue);
        expect(result.llmOutput, contains('"mode":"agent"'));
        expect(result.llmOutput, contains('headless'));
        expect(bridge.controlCalls, <(String, bool)>[('sess-1', true)]);
      },
    );

    test('release: hands the wheel back', () async {
      final _ScriptedBridge bridge = _ScriptedBridge()
        ..controlReply = <String, dynamic>{
          'ok': true,
          'mode': 'user',
          'hint': 'the user is back in control',
        };
      final ToolResult result = await build(bridge).execute(
        'browser_live_control',
        <String, dynamic>{'action': 'release'},
        sessionId: 'sess-1',
      );

      expect(result.ok, isTrue);
      expect(result.llmOutput, contains('"mode":"user"'));
      expect(bridge.controlCalls, <(String, bool)>[('sess-1', false)]);
    });

    test(
      'an unknown action is rejected before the bridge is touched',
      () async {
        final _ScriptedBridge bridge = _ScriptedBridge();
        final ToolResult result = await build(bridge).execute(
          'browser_live_control',
          <String, dynamic>{'action': 'steal'},
          sessionId: 'sess-1',
        );

        expect(result.ok, isFalse);
        expect(result.llmOutput, contains('unknown action "steal"'));
        expect(result.llmOutput, contains('"take"'));
        expect(result.llmOutput, contains('"release"'));
        expect(bridge.controlCalls, isEmpty);
      },
    );

    test('a refused control surfaces the bridge error', () async {
      final _ScriptedBridge bridge = _ScriptedBridge()
        ..controlReply = <String, dynamic>{
          'ok': false,
          'error': 'the Live Browser is not attached to this chat session',
        };
      final ToolResult result = await build(bridge).execute(
        'browser_live_control',
        <String, dynamic>{'action': 'take'},
        sessionId: 'sess-1',
      );

      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('not attached to this chat'));
    });

    test('no bridge: honest unavailable error', () async {
      final ToolResult result = await build(null).execute(
        'browser_live_control',
        <String, dynamic>{'action': 'take'},
        sessionId: 'sess-1',
      );

      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('unavailable in this build'));
    });

    test('automation disabled: the same Settings guard as the other '
        'browser tools', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      final ToolResult result = await build(bridge, automation: false).execute(
        'browser_live_control',
        <String, dynamic>{'action': 'take'},
        sessionId: 'sess-1',
      );

      expect(result.ok, isFalse);
      expect(result.llmOutput, 'Browser automation is disabled in Settings.');
      expect(bridge.controlCalls, isEmpty);
    });
  });

  group('the live-context activity hook (markActive)', () {
    test('a browser tool with context "live" pings markActive with the '
        'chat session BEFORE the operation runs', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('browser_navigate', <String, dynamic>{
        'url': 'https://example.com',
        'context': 'live',
      }, sessionId: 'sess-1');

      expect(bridge.markActiveCalls, <String>['sess-1']);
    });

    test('run_js with context "live" pings too (every _browserTools '
        'member honors the hook)', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('run_js', <String, dynamic>{
        'code': '1+1',
        'context': 'live',
      }, sessionId: 'sess-1');

      expect(bridge.markActiveCalls, <String>['sess-1']);
    });

    test('browser tools WITHOUT a context never ping', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('browser_navigate', <String, dynamic>{
        'url': 'https://example.com',
      }, sessionId: 'sess-1');
      await build(bridge).execute(
        'browser_live_status',
        <String, dynamic>{},
        sessionId: 'sess-1',
      );

      expect(bridge.markActiveCalls, isEmpty);
    });

    test('a named context other than "live" never pings', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('browser_navigate', <String, dynamic>{
        'url': 'https://example.com',
        'context': 'work',
      }, sessionId: 'sess-1');

      expect(bridge.markActiveCalls, isEmpty);
    });

    test('no session id: nothing to ping for', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('browser_navigate', <String, dynamic>{
        'url': 'https://example.com',
        'context': 'live',
      });

      expect(bridge.markActiveCalls, isEmpty);
    });

    test('a throwing bridge never blocks the operation (best-effort '
        'contract)', () async {
      final _ScriptedBridge bridge = _ScriptedBridge()
        ..markActiveFailure = StateError('bridge exploded');
      final ToolResult result = await build(bridge).execute(
        'browser_navigate',
        <String, dynamic>{'url': 'https://example.com', 'context': 'live'},
        sessionId: 'sess-1',
      );

      // The single-engine automation cannot do named contexts — the
      // honest degradation proves the operation itself ran (and was
      // NOT swallowed by the throwing ping).
      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('not supported'));
      expect(bridge.markActiveCalls, <String>['sess-1']);
    });
  });

  group('tool schemas', () {
    test('the agent toolset carries the two live-browser tools, NOT the '
        'removed browser_live_open', () {
      final Map<String, Map<String, dynamic>> byName =
          <String, Map<String, dynamic>>{
            for (final Map<String, dynamic> tool in buildAgentTools())
              (tool['function'] as Map<String, dynamic>)['name'].toString():
                  (tool['function'] as Map<String, dynamic>),
          };
      // v1.64.0: the AI never opens the Live Browser screen for the
      // user — the tool is gone.
      expect(byName, isNot(contains('browser_live_open')));
      expect(byName, contains('browser_live_status'));
      expect(byName, contains('browser_live_control'));

      final Map<String, dynamic> control =
          byName['browser_live_control']!['parameters'] as Map<String, dynamic>;
      expect(control['required'], <String>['action']);
      expect(
        ((control['properties'] as Map<String, dynamic>)['action']
            as Map<String, dynamic>)['enum'],
        <String>['take', 'release'],
      );

      // The system prompt teaches the model the live-session semantics.
      expect(agentSystemPrompt, isNot(contains('browser_live_open')));
      expect(agentSystemPrompt, contains('browser_live_status'));
      expect(agentSystemPrompt, contains('browser_live_control'));
      expect(agentSystemPrompt, contains('NEVER open that screen'));

      // v1.67.0 — the navigate context parameter documents that the
      // DEFAULT (omitted) surface is the user's Live Browser session:
      // the agent's browsing is always visible there.
      final Map<String, dynamic> navigate =
          byName['browser_navigate']!['parameters'] as Map<String, dynamic>;
      expect(
        ((navigate['properties'] as Map<String, dynamic>)['context']
            as Map<String, dynamic>)['description'],
        contains('Live Browser session'),
      );
      // The system prompt teaches the live session as the DEFAULT
      // browsing surface (v1.67.0 routing).
      expect(agentSystemPrompt, contains('your DEFAULT browsing surface'));
    });
  });
}
