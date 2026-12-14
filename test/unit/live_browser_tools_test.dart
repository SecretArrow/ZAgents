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
  _ScriptedBridge({this.openOutcome = const LiveBrowserOpenOutcome(ok: true)});

  final List<(String, String?, bool)> openCalls = <(String, String?, bool)>[];
  final List<String> statusCalls = <String>[];
  final List<(String, bool)> controlCalls = <(String, bool)>[];

  LiveBrowserOpenOutcome openOutcome;
  Map<String, dynamic> statusReply = <String, dynamic>{
    'open': true,
    'mode': 'agent',
  };
  Map<String, dynamic> controlReply = <String, dynamic>{
    'ok': true,
    'mode': 'agent',
  };

  LiveBrowserBridge asBridge() => LiveBrowserBridge(
    open: (String sessionId, {String? url, bool takeControl = true}) async {
      openCalls.add((sessionId, url, takeControl));
      return openOutcome;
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

  group('browser_live_open', () {
    test(
      'ok: tells the model to drive context "live" and shows the url',
      () async {
        final _ScriptedBridge bridge = _ScriptedBridge();
        final ToolResult result = await build(bridge).execute(
          'browser_live_open',
          <String, dynamic>{'url': 'https://example.com'},
          sessionId: 'sess-1',
        );

        expect(result.ok, isTrue);
        expect(result.llmOutput, contains('screen opened'));
        expect(result.llmOutput, contains('context: "live"'));
        expect(result.llmOutput, contains('https://example.com'));
        expect(result.llmOutput, contains('release'));
        expect(result.displayText, 'live browser opened');
        expect(bridge.openCalls, <(String, String?, bool)>[
          ('sess-1', 'https://example.com', true),
        ]);
      },
    );

    test('take_control=false is honored end to end', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      await build(bridge).execute('browser_live_open', <String, dynamic>{
        'take_control': false,
      }, sessionId: 'sess-1');

      expect(bridge.openCalls.single, ('sess-1', null, false));
    });

    test('already-open outcome is reported as control re-applied', () async {
      final _ScriptedBridge bridge = _ScriptedBridge(
        openOutcome: const LiveBrowserOpenOutcome(ok: true, alreadyOpen: true),
      );
      final ToolResult result = await build(
        bridge,
      ).execute('browser_live_open', <String, dynamic>{}, sessionId: 'sess-1');

      expect(result.ok, isTrue);
      expect(result.llmOutput, contains('already open'));
    });

    test('a refused open surfaces the honest reason', () async {
      final _ScriptedBridge bridge = _ScriptedBridge(
        openOutcome: const LiveBrowserOpenOutcome(
          ok: false,
          error: 'the shell never answered',
        ),
      );
      final ToolResult result = await build(
        bridge,
      ).execute('browser_live_open', <String, dynamic>{}, sessionId: 'sess-1');

      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('browser_live_open'));
      expect(result.llmOutput, contains('the shell never answered'));
    });

    test(
      'no bridge: the tool degrades to an honest unavailable error',
      () async {
        final ToolResult result = await build(null).execute(
          'browser_live_open',
          <String, dynamic>{},
          sessionId: 'sess-1',
        );

        expect(result.ok, isFalse);
        expect(result.llmOutput, contains('unavailable in this build'));
      },
    );

    test('automation disabled: the same Settings guard as the other '
        'browser tools', () async {
      final _ScriptedBridge bridge = _ScriptedBridge();
      final ToolResult result = await build(
        bridge,
        automation: false,
      ).execute('browser_live_open', <String, dynamic>{}, sessionId: 'sess-1');

      expect(result.ok, isFalse);
      expect(result.llmOutput, 'Browser automation is disabled in Settings.');
      expect(bridge.openCalls, isEmpty);
    });
  });

  group('browser_live_status', () {
    test('returns the bridge snapshot as JSON for the model', () async {
      final _ScriptedBridge bridge = _ScriptedBridge()
        ..statusReply = <String, dynamic>{
          'open': false,
          'mode': 'closed',
          'hint': 'call browser_live_open',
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
      expect(decoded['mode'], 'closed');
      expect(decoded['hint'], 'call browser_live_open');
      expect(result.displayText, 'live browser: closed');
      expect(bridge.statusCalls, <String>['sess-1']);
    });

    test(
      'no bridge / automation disabled degrade like browser_live_open',
      () async {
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
        expect(
          disabled.llmOutput,
          'Browser automation is disabled in Settings.',
        );
        expect(bridge.statusCalls, isEmpty);
      },
    );
  });

  group('browser_live_control', () {
    test(
      'take: flips the gate and reminds the model of context "live"',
      () async {
        final _ScriptedBridge bridge = _ScriptedBridge();
        final ToolResult result = await build(bridge).execute(
          'browser_live_control',
          <String, dynamic>{'action': 'take'},
          sessionId: 'sess-1',
        );

        expect(result.ok, isTrue);
        expect(result.llmOutput, contains('"mode":"agent"'));
        expect(result.llmOutput, contains('context: "live"'));
        expect(bridge.controlCalls, <(String, bool)>[('sess-1', true)]);
      },
    );

    test('release: hands the wheel back without the live hint', () async {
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
      expect(result.llmOutput, isNot(contains('pass context')));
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
          'error': 'the Live Browser screen is not open',
        };
      final ToolResult result = await build(bridge).execute(
        'browser_live_control',
        <String, dynamic>{'action': 'take'},
        sessionId: 'sess-1',
      );

      expect(result.ok, isFalse);
      expect(result.llmOutput, contains('screen is not open'));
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
  });

  group('tool schemas', () {
    test('the agent toolset carries the three live-browser tools with '
        'their argument contracts', () {
      final Map<String, Map<String, dynamic>> byName =
          <String, Map<String, dynamic>>{
            for (final Map<String, dynamic> tool in buildAgentTools())
              (tool['function'] as Map<String, dynamic>)['name'].toString():
                  (tool['function'] as Map<String, dynamic>),
          };
      expect(byName, contains('browser_live_open'));
      expect(byName, contains('browser_live_status'));
      expect(byName, contains('browser_live_control'));

      final Map<String, dynamic> open =
          byName['browser_live_open']!['parameters'] as Map<String, dynamic>;
      expect(open['required'], isEmpty);
      expect(
        (open['properties'] as Map<String, dynamic>).keys,
        containsAll(<String>['url', 'take_control']),
      );

      final Map<String, dynamic> control =
          byName['browser_live_control']!['parameters'] as Map<String, dynamic>;
      expect(control['required'], <String>['action']);
      expect(
        ((control['properties'] as Map<String, dynamic>)['action']
            as Map<String, dynamic>)['enum'],
        <String>['take', 'release'],
      );

      // The system prompt teaches the model WHEN to open the live browser.
      expect(agentSystemPrompt, contains('browser_live_open'));
      expect(agentSystemPrompt, contains('browser_live_status'));
      expect(agentSystemPrompt, contains('browser_live_control'));
    });
  });
}
