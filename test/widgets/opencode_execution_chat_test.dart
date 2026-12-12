import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/main.dart';
import 'package:zagents/di.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/services/agent_controller.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';

import '../../test/support/test_doubles.dart';

/// v1.57.0 — OpenCode Serve EXECUTION mode wiring tests (widget level).
///
/// The chat controller's execution branch must ride the WHOLE stack: the
/// composer sends a message, [_completeWithRetry] delegates the turn to
/// the OpenCode task runner instead of a plain streamed completion, and
/// the runner drives the scripted `opencode serve` v2 API through the
/// very client `ref.read(llmClientProvider)` hands back (create session
/// → protocol prompt → live SSE → message read). The final assistant
/// message must carry the agent's verified result plus the artifacts
/// suffix, and with the toggle OFF the plain provider path must run with
/// the runner never engaged.

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

/// One SSE frame: `data: {json}\n\n` — the terminator the transport's
/// parser splits frames on.
String _sseFrame(Map<String, dynamic> envelope) =>
    'data: ${jsonEncode(envelope)}\n\n';

Map<String, dynamic> _evt(String type, Map<String, dynamic> data) =>
    <String, dynamic>{'id': 'evt_1', 'type': type, 'data': data};

Map<String, dynamic> _connected() => <String, dynamic>{
  'id': 'evt_0',
  'type': 'server.connected',
  'data': <String, dynamic>{'timestamp': '2026-02-01T00:00:00.000Z'},
};

Map<String, dynamic> _started(String sessionId) => _evt(
  'session.execution.started',
  <String, dynamic>{'sessionID': sessionId},
);

Map<String, dynamic> _delta(String sessionId, String text) => _evt(
  'session.text.delta',
  <String, dynamic>{'sessionID': sessionId, 'delta': text},
);

Map<String, dynamic> _succeeded(String sessionId) => _evt(
  'session.execution.succeeded',
  <String, dynamic>{'sessionID': sessionId},
);

Map<String, dynamic> _toolInputStarted(
  String sessionId,
  String id,
  String name,
) => _evt('session.tool.input.started', <String, dynamic>{
  'sessionID': sessionId,
  'assistantMessageID': 'msg_a1',
  'id': id,
  'name': name,
});

Map<String, dynamic> _toolSuccess(
  String sessionId,
  String id,
  List<Map<String, dynamic>> content,
) => _evt('session.tool.success', <String, dynamic>{
  'sessionID': sessionId,
  'assistantMessageID': 'msg_a1',
  'id': id,
  'executed': true,
  'content': content,
});

List<Map<String, dynamic>> _textContent(String text) => <Map<String, dynamic>>[
  <String, dynamic>{'type': 'text', 'text': text},
];

Map<String, dynamic> _userMessage(String id, String text) => <String, dynamic>{
  'id': id,
  'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
  'text': text,
  'type': 'user',
};

Map<String, dynamic> _assistantMessage(String id, String text) =>
    <String, dynamic>{
      'id': id,
      'time': <String, dynamic>{
        'created': '2026-02-01T00:00:01.000Z',
        'completed': '2026-02-01T00:00:05.000Z',
      },
      'type': 'assistant',
      'model': <String, dynamic>{
        'id': 'claude-sonnet-4-5',
        'providerID': 'anthropic',
      },
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': text},
      ],
      'finish': <String, dynamic>{'reason': 'stop'},
    };

Map<String, dynamic> _idle(String outcome) => <String, dynamic>{
  'id': 'idle_1',
  'type': 'idle',
  'outcome': outcome,
};

Map<String, dynamic> _promptEnvelope(String id) => <String, dynamic>{
  'data': <String, dynamic>{
    'id': id,
    'type': 'user',
    'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
  },
};

/// A scripted SSE response: [frames] (each already ending in `\n\n`)
/// render as the whole event-bus body.
class _SseStep {
  _SseStep(this.frames);

  final List<String> frames;

  http.StreamedResponse _response(http.BaseRequest request) =>
      http.StreamedResponse(
        http.ByteStream.fromBytes(utf8.encode(frames.join())),
        200,
        headers: <String, String>{'content-type': 'text/event-stream'},
        request: request,
      );
}

/// A fake OpenCode Serve answering a FIXED sequence of steps while
/// recording every request (method, URL, body) the transport issues.
/// A step is either a buffered [http.Response] or an [_SseStep];
/// overflow requests answer 500 so the request-sequence assertions stay
/// the primary failure signal.
class _ScriptedServer {
  _ScriptedServer(this._steps);

  final List<Object> _steps;

  final List<String> methods = <String>[];
  final List<String> urls = <String>[];
  final List<String> bodies = <String>[];
  int _index = 0;

  Future<http.StreamedResponse> _handle(
    http.BaseRequest request,
    http.ByteStream bodyStream,
  ) async {
    methods.add(request.method);
    urls.add(request.url.toString());
    bodies.add(request is http.Request ? request.body : '');
    if (_index >= _steps.length) {
      return _streamed(http.Response('overflow', 500), request);
    }
    final Object step = _steps[_index++];
    if (step is _SseStep) return step._response(request);
    return _streamed(step as http.Response, request);
  }

  static http.StreamedResponse _streamed(
    http.Response response,
    http.BaseRequest request,
  ) => http.StreamedResponse(
    http.ByteStream.fromBytes(utf8.encode(response.body)),
    response.statusCode,
    contentLength: response.contentLength,
    request: request,
    headers: response.headers,
    isRedirect: response.isRedirect,
    persistentConnection: response.persistentConnection,
    reasonPhrase: response.reasonPhrase,
  );

  http.Client get asClient => MockClient.streaming(_handle);
}

/// The preset under test: the built-in OpenCode Serve provider, its
/// default port, the server password and a parseable provider/model
/// pair. Plain chat mode (no client-side tools) and no auto-title side
/// calls keep the scripted request sequence exact.
AppSettings _settings({required bool opencodeExecutionMode}) => AppSettings(
  providerName: 'OpenCode Serve',
  baseUrl: 'http://127.0.0.1:4096',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
  engine: LlmEngine.opencodeServe,
  opencodeExecutionMode: opencodeExecutionMode,
  agentMode: false,
  autoTitle: false,
  autoRetryEnabled: false,
);

/// The app under test plus a handle on its provider container, wired
/// exactly like chat_flow_test.dart's harness (testOverrides + real
/// chat store on a temp dir).
Widget _wrap({
  required Directory dir,
  required LlmClient llm,
  required AppSettings settings,
  required void Function(ProviderContainer container) onContainer,
}) => ProviderScope(
  overrides: testOverrides(
    llm: llm,
    dir: dir,
    settings: settings,
    writeScreenshots: false,
  ),
  child: Builder(
    builder: (BuildContext context) {
      onContainer(ProviderScope.containerOf(context));
      return const ZAgentsApp();
    },
  ),
);

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('zagents_opencode_exec');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  testWidgets('execution mode on: chat task runs on the opencode VM', (
    WidgetTester tester,
  ) async {
    // Fresh prefs for the session registry and the task repository (the
    // run itself is transient — persist: false never writes tasks).
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _ScriptedServer server = _ScriptedServer(<Object>[
      // ensureSession: fresh conversation key → ONE untitled create.
      _json(<String, dynamic>{
        'data': <String, dynamic>{'id': 'ses_exec'},
      }),
      // Turn 1 prompt: the runner prepends the ZAGENTS protocol header.
      _json(_promptEnvelope('msg_u1')),
      // The live bus: a bash tool runs, a delta streams, the run ends.
      _SseStep(<String>[
        _sseFrame(_connected()),
        _sseFrame(_toolInputStarted('ses_exec', 'tool_1', 'bash')),
        _sseFrame(_delta('ses_exec', 'work done')),
        _sseFrame(_toolSuccess('ses_exec', 'tool_1', _textContent('done'))),
        _sseFrame(_succeeded('ses_exec')),
      ]),
      // Message read: the final assistant text carries the markers.
      _json(<String, dynamic>{
        'data': <Map<String, dynamic>>[
          _userMessage('msg_u1', 'objective'),
          _assistantMessage(
            'msg_a1',
            'All finished.\nZAGENTS-COMPLETE: shipped the module\n'
                'ZAGENTS-ARTIFACTS: /tmp/out.py',
          ),
        ],
      }),
    ]);
    late ProviderContainer container;
    await tester.pumpWidget(
      _wrap(
        dir: tempDir,
        llm: OpenCodeServeClient(
          client: server.asClient,
          offloadIsolate: false,
        ),
        settings: _settings(opencodeExecutionMode: true),
        onContainer: (ProviderContainer c) => container = c,
      ),
    );
    await tester.pump();

    await tester.enterText(
      find.byKey(const Key('composer-field')),
      'Ship the module',
    );
    await tester.tap(find.byKey(const Key('send-button')));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    // Flush the follower's orphaned abort-poll timer (a Future.any
    // delayed that the terminal event beat — it fires harmlessly but
    // must not outlive the test).
    await tester.pump(const Duration(seconds: 3));

    // The runner path on the wire: create, protocol prompt, event bus,
    // ONE message read — in that order.
    expect(server.methods, <String>['POST', 'POST', 'GET', 'GET']);
    expect(server.urls[0], 'http://127.0.0.1:4096/api/session');
    expect(server.bodies[1], contains('ZAGENTS EXECUTION PROTOCOL'));
    expect(server.bodies[1], contains('Ship the module'));

    // The assistant answer: the final turn text plus the artifacts
    // suffix the controller's execution branch appends.
    final ChatState chat = container.read(chatControllerProvider);
    expect(chat.error, isNull);
    final List<String> assistant = <String>[
      for (final ChatMessage m in chat.messages)
        if (m.role == Role.assistant) m.content,
    ];
    expect(assistant.join('\n'), contains('shipped the module'));
    expect(assistant.join('\n'), contains('Artifacts: /tmp/out.py'));
    expect(find.byKey(const Key('send-button')), findsOneWidget);
  });

  testWidgets('execution mode off: plain provider path, no runner', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _ScriptedServer server = _ScriptedServer(<Object>[
      // The NORMAL persistent-session flow: untitled create → prompt →
      // live stream → message read.
      _json(<String, dynamic>{
        'data': <String, dynamic>{'id': 'ses_chat'},
      }),
      _json(_promptEnvelope('msg_u1')),
      _SseStep(<String>[
        _sseFrame(_connected()),
        _sseFrame(_started('ses_chat')),
        _sseFrame(_delta('ses_chat', 'Normal answer')),
        _sseFrame(_succeeded('ses_chat')),
      ]),
      _json(<String, dynamic>{
        'data': <Map<String, dynamic>>[
          _userMessage('msg_u1', 'Ship the module please'),
          _assistantMessage('msg_a1', 'Normal chat answer.'),
          _idle('succeeded'),
        ],
      }),
    ]);
    late ProviderContainer container;
    await tester.pumpWidget(
      _wrap(
        dir: tempDir,
        llm: OpenCodeServeClient(
          client: server.asClient,
          offloadIsolate: false,
        ),
        settings: _settings(opencodeExecutionMode: false),
        onContainer: (ProviderContainer c) => container = c,
      ),
    );
    await tester.pump();

    await tester.enterText(
      find.byKey(const Key('composer-field')),
      'Ship the module please',
    );
    await tester.tap(find.byKey(const Key('send-button')));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 15),
    );
    await tester.pump(const Duration(seconds: 3));

    // The plain path: the persistent-session prompt is the LAST user
    // message's bare text — the runner's protocol-header prompt (and
    // every ZAGENTS marker) never went out.
    expect(server.methods, <String>['POST', 'POST', 'GET', 'GET']);
    expect(jsonDecode(server.bodies[1]), <String, dynamic>{
      'text': 'Ship the module please',
    });
    for (final String body in server.bodies) {
      expect(body.contains('ZAGENTS'), isFalse);
    }

    final ChatState chat = container.read(chatControllerProvider);
    expect(chat.error, isNull);
    final List<String> assistant = <String>[
      for (final ChatMessage m in chat.messages)
        if (m.role == Role.assistant) m.content,
    ];
    expect(assistant.join('\n'), contains('Normal chat answer.'));
    expect(assistant.join('\n'), isNot(contains('Artifacts:')));
    expect(find.byKey(const Key('send-button')), findsOneWidget);
  });
}
