import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';
import 'package:zagents/services/opencode_session_registry.dart';
import 'package:zagents/services/opencode_task_model.dart';

/// The preset under test: trailing slash on the base URL (stripped), a
/// password and a parseable provider/model pair.
const LlmConfig _config = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
);

/// Basic auth value the fakes must see on EVERY request:
/// base64('opencode:secret').
const String _basicAuth = 'Basic b3BlbmNvZGU6c2VjcmV0';

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

Map<String, String> _lower(Map<String, String> headers) => <String, String>{
  for (final MapEntry<String, String> e in headers.entries)
    e.key.toLowerCase(): e.value,
};

/// One SSE frame: `data: {json}\n\n` — the `\n\n` terminator is what
/// the transport's parser splits frames on.
String _sseFrame(Map<String, dynamic> envelope) =>
    'data: ${jsonEncode(envelope)}\n\n';

/// A scripted SSE response: [frames] (complete frame strings, each
/// already ending in `\n\n`) render as the whole event-bus body.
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
/// recording every request (method, URL, headers, body) as seen by the
/// transport. A step is either a buffered [http.Response] or an
/// [_SseStep] pre-rendered event stream. Overflow requests are answered
/// 500 so the request-count and sequence assertions stay the primary
/// failure signal.
class _ScriptedServer {
  _ScriptedServer(this._steps);

  final List<Object> _steps;

  final List<String> methods = <String>[];
  final List<String> urls = <String>[];
  final List<Map<String, String>> headerSets = <Map<String, String>>[];
  final List<String> bodies = <String>[];
  int _index = 0;

  Future<http.StreamedResponse> _handle(
    http.BaseRequest request,
    http.ByteStream bodyStream,
  ) async {
    methods.add(request.method);
    urls.add(request.url.toString());
    headerSets.add(_lower(request.headers));
    bodies.add(request is http.Request ? request.body : '');
    if (_index >= _steps.length) {
      return _streamed(
        http.Response('unexpected request overflow', 500),
        request,
      );
    }
    final Object step = _steps[_index++];
    if (step is _SseStep) {
      return step._response(request);
    }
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

/// The event-bus request the transport must issue: `/api/event` with
/// the `types` filter as REPEATED query parameters — a comma-joined
/// value is invalid on that endpoint.
void _checkEventUrl(_ScriptedServer server, int index) {
  final Uri uri = Uri.parse(server.urls[index]);
  expect(uri.path, '/api/event');
  expect(uri.query, isNot(contains(',')));
  expect(uri.queryParametersAll['types'], kOpenCodeEventTypes);
}

/// Basic auth on every request the scripted server saw so far.
void _checkAuthOnEvery(_ScriptedServer server) {
  for (final Map<String, String> headers in server.headerSets) {
    expect(headers['authorization'], _basicAuth);
  }
}

Map<String, dynamic> _evt(String type, Map<String, dynamic> data) =>
    <String, dynamic>{'id': 'evt_1', 'type': type, 'data': data};

/// The server.connected envelope every bus connection greets with.
Map<String, dynamic> _connected() => <String, dynamic>{
  'id': 'evt_0',
  'type': 'server.connected',
  'data': <String, dynamic>{'timestamp': '2026-02-01T00:00:00.000Z'},
};

Map<String, dynamic> _delta(String sessionId, String text) => _evt(
  'session.text.delta',
  <String, dynamic>{'sessionID': sessionId, 'delta': text},
);

Map<String, dynamic> _foreignDelta(String text) => _evt(
  'session.text.delta',
  <String, dynamic>{'sessionID': 'ses_other', 'delta': text},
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

Map<String, dynamic> _toolFailed(String sessionId, String id, String message) =>
    _evt('session.tool.failed', <String, dynamic>{
      'sessionID': sessionId,
      'assistantMessageID': 'msg_a1',
      'id': id,
      'error': <String, dynamic>{'type': 'unknown', 'message': message},
    });

/// A one-element Tool.Content[] carrying one text part.
List<Map<String, dynamic>> _textContent(String text) {
  return <Map<String, dynamic>>[
    <String, dynamic>{'type': 'text', 'text': text},
  ];
}

Map<String, dynamic> _userMessage(String id, String text) => <String, dynamic>{
  'id': id,
  'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
  'text': text,
  'type': 'user',
};

Map<String, dynamic> _assistantMessage(
  String id,
  String text, {
  Map<String, dynamic>? tokens,
  List<Map<String, dynamic>> toolParts = const <Map<String, dynamic>>[],
}) => <String, dynamic>{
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
    <String, dynamic>{'type': 'reasoning', 'text': 'internal thoughts'},
    <String, dynamic>{'type': 'text', 'text': text},
    ...toolParts,
  ],
  'finish': <String, dynamic>{'reason': 'stop'},
  'tokens': ?tokens,
};

/// A `tool` assistant content part in the v2 message shape: `name` plus
/// a `state` object whose `status` is completed / error / running.
Map<String, dynamic> _messageToolPart(
  String name,
  String status, {
  List<Map<String, dynamic>>? content,
  String? errorMessage,
}) => <String, dynamic>{
  'type': 'tool',
  'id': 'tool_m',
  'name': name,
  'state': <String, dynamic>{
    'status': status,
    'content': ?content,
    if (errorMessage != null)
      'error': <String, dynamic>{'type': 'unknown', 'message': errorMessage},
  },
};

Map<String, dynamic> _tokens() => <String, dynamic>{
  'input': 12,
  'output': 34,
  'reasoning': 2,
  'cache': <String, dynamic>{'read': 3, 'write': 4},
};

/// The queued inbox item the prompt endpoint answers.
Map<String, dynamic> _promptEnvelope(String id) => <String, dynamic>{
  'data': <String, dynamic>{
    'id': id,
    'type': 'user',
    'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
  },
};

void main() {
  group('ensureSession', () {
    test('fresh key: ONE create, registry row saved', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final String id = await client.ensureSession(
        config: _config,
        conversationKey: 'task-1',
      );

      expect(id, 'ses_1');
      expect(server.methods, <String>['POST']);
      expect(server.urls.single, 'http://127.0.0.1:4096/api/session');
      _checkAuthOnEvery(server);
      // Persistent-style create: model only (the server titles it)
      // plus the v1.65.0 control-mode ruleset — the default fullControl
      // rules in BOTH wire shapes on every create.
      final Map<String, dynamic> createBody =
          jsonDecode(server.bodies.single) as Map<String, dynamic>;
      expect(createBody.keys.toList(), <String>[
        'model',
        'permissions',
        'permission',
      ]);
      expect(createBody['permissions'], <Map<String, String>>[
        <String, String>{'action': '*', 'resource': '*', 'effect': 'allow'},
        <String, String>{
          'action': 'artifact_publish',
          'resource': '*',
          'effect': 'allow',
        },
      ]);
      expect(createBody['permission'], <Map<String, String>>[
        <String, String>{'permission': '*', 'pattern': '*', 'action': 'allow'},
      ]);
      // The registry binds the task key to the session with the pair.
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      final OpenCodeSessionEntry? entry = await registry.find('task-1');
      expect(entry?.sessionId, 'ses_1');
      expect(entry?.providerId, 'anthropic');
      expect(entry?.modelId, 'claude-sonnet-4-5');
    });

    test('remembered key: NO create, remembered id returned', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey:
            '{"task-1":{"sessionId":"ses_9",'
            '"providerId":"anthropic","modelId":"claude-sonnet-4-5"}}',
      });
      final _ScriptedServer server = _ScriptedServer(<Object>[]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final String id = await client.ensureSession(
        config: _config,
        conversationKey: 'task-1',
      );

      expect(id, 'ses_9');
      // No create AND no model reconcile — zero requests at all.
      expect(server.methods, isEmpty);
    });

    test('null key: ONE throwaway create, registry stays empty', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final String id = await client.ensureSession(config: _config);

      expect(id, 'ses_1');
      expect(server.methods, <String>['POST']);
      _checkAuthOnEvery(server);
      // Throwaway style: titled ZAgents, like the ephemeral side calls.
      final Map<String, dynamic> createBody =
          jsonDecode(server.bodies.single) as Map<String, dynamic>;
      expect(createBody['title'], 'ZAgents');
      expect(createBody['model'], <String, dynamic>{
        'providerID': 'anthropic',
        'id': 'claude-sonnet-4-5',
      });
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(OpenCodeSessionRegistry.kPrefsKey), isNull);
    });
  });

  group('runTurn', () {
    test('happy path: flat text body, live deltas, tool activities', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(_promptEnvelope('msg_u1')),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_toolInputStarted('ses_1', 'tool_1', 'bash')),
          _sseFrame(_delta('ses_1', 'All ')),
          _sseFrame(_delta('ses_1', 'done')),
          _sseFrame(_toolSuccess('ses_1', 'tool_1', _textContent('done - ok'))),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'do it'),
            _assistantMessage(
              'msg_a1',
              'All done',
              tokens: _tokens(),
              toolParts: <Map<String, dynamic>>[
                _messageToolPart(
                  'bash',
                  'completed',
                  content: _textContent('duplicate must be suppressed'),
                ),
              ],
            ),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      final List<String> deltas = <String>[];
      final List<OpenCodeToolActivity> liveTools = <OpenCodeToolActivity>[];

      final OpenCodeTurnOutcome outcome = await client.runTurn(
        config: _config,
        sessionId: 'ses_1',
        text: 'do it',
        onDelta: deltas.add,
        onToolActivity: liveTools.add,
      );

      expect(outcome.content, 'All done');
      expect(outcome.usage!.promptTokens, 12);
      expect(outcome.usage!.completionTokens, 34);
      // Live deltas streamed, never re-emitted at the end.
      expect(deltas, <String>['All ', 'done']);

      // The bus trail: bash started, then bash success with the first
      // text part as detail. The message's OWN bash part was NOT added
      // — the bus already covered that tool name.
      expect(outcome.toolActivities, hasLength(2));
      final OpenCodeToolActivity started = outcome.toolActivities[0];
      expect(started.tool, 'bash');
      expect(started.state, 'started');
      expect(started.at, isNotNull);
      final OpenCodeToolActivity success = outcome.toolActivities[1];
      expect(success.tool, 'bash');
      expect(success.state, 'success');
      expect(success.detail, 'done - ok');
      // The live tap saw exactly the same two, in order.
      expect(
        liveTools.map((OpenCodeToolActivity a) => a.state).toList(),
        <String>['started', 'success'],
      );

      // Prompt, event bus, ONE message read — in that order.
      expect(server.methods, <String>['POST', 'GET', 'GET']);
      expect(server.urls[0], 'http://127.0.0.1:4096/api/session/ses_1/prompt');
      _checkEventUrl(server, 1);
      expect(
        server.urls[2],
        'http://127.0.0.1:4096/api/session/ses_1/message'
        '?order=asc&limit=200',
      );
      _checkAuthOnEvery(server);
      // The prompt body is exactly the flat text.
      final Map<String, dynamic> promptBody =
          jsonDecode(server.bodies[0]) as Map<String, dynamic>;
      expect(promptBody, <String, dynamic>{'text': 'do it'});
    });

    test('foreign-session tool events are ignored', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(_promptEnvelope('msg_u1')),
        _SseStep(<String>[
          _sseFrame(_connected()),
          // Another client's session on the same bus — dropped before
          // the tool parser ever runs, exactly like foreign deltas.
          _sseFrame(_toolInputStarted('ses_other', 'tool_x', 'bash')),
          _sseFrame(_toolSuccess('ses_other', 'tool_x', _textContent('no'))),
          _sseFrame(_foreignDelta('not ours')),
          // A success for OUR session whose input.started never arrived
          // (the bus never replays past events) — unattributable, so it
          // is dropped and left to the message read instead.
          _sseFrame(_toolSuccess('ses_1', 'tool_z', _textContent('late'))),
          _sseFrame(_delta('ses_1', 'ok')),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'do it'),
            _assistantMessage('msg_a1', 'ok'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final OpenCodeTurnOutcome outcome = await client.runTurn(
        config: _config,
        sessionId: 'ses_1',
        text: 'do it',
      );

      expect(outcome.content, 'ok');
      // Nothing foreign leaked into the tool trail — and the message
      // itself carries no tool parts, so the trail stays empty.
      expect(outcome.toolActivities, isEmpty);
    });

    test('404 on the prompt surfaces as LlmException (caller heals)', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{'message': 'session not found'}, status: 404),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      await expectLater(
        client.runTurn(config: _config, sessionId: 'ses_dead', text: 'go'),
        throwsA(
          isA<LlmException>().having(
            (LlmException e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );

      expect(server.methods, <String>['POST']);
      expect(
        server.urls.single,
        'http://127.0.0.1:4096/api/session/ses_dead/prompt',
      );
      _checkAuthOnEvery(server);
    });

    test(
      'unhealthy stream: long-poll fallback, message-mined tool parts',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _json(_promptEnvelope('msg_u1')),
          http.Response('event stream unavailable', 500),
          http.Response('', 204), // wait
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_u1', 'do it'),
              _assistantMessage(
                'msg_a1',
                'All done',
                toolParts: <Map<String, dynamic>>[
                  _messageToolPart(
                    'read',
                    'completed',
                    content: _textContent('42 lines'),
                  ),
                  _messageToolPart(
                    'edit',
                    'error',
                    errorMessage: 'permission denied',
                  ),
                ],
              ),
            ],
          }),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );
        final List<String> deltas = <String>[];

        final OpenCodeTurnOutcome outcome = await client.runTurn(
          config: _config,
          sessionId: 'ses_1',
          text: 'do it',
          onDelta: deltas.add,
        );

        expect(outcome.content, 'All done');
        // Nothing streamed live — the finished text is ONE delta, the
        // v1.55 fallback behavior.
        expect(deltas, <String>['All done']);
        // No bus coverage: the message's OWN tool parts are the trail.
        expect(outcome.toolActivities, hasLength(2));
        expect(outcome.toolActivities[0].tool, 'read');
        expect(outcome.toolActivities[0].state, 'success');
        expect(outcome.toolActivities[0].detail, '42 lines');
        expect(outcome.toolActivities[1].tool, 'edit');
        expect(outcome.toolActivities[1].state, 'failed');
        expect(outcome.toolActivities[1].detail, 'permission denied');
        // prompt, failed event-bus attach, wait, read — in that order.
        expect(server.methods, <String>['POST', 'GET', 'POST', 'GET']);
        expect(
          server.urls[2],
          'http://127.0.0.1:4096/api/experimental/session/ses_1/wait',
        );
        _checkAuthOnEvery(server);
      },
    );

    test('entry abort throws LlmAbortedException, no request', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      await expectLater(
        client.runTurn(
          config: _config,
          sessionId: 'ses_1',
          text: 'go',
          shouldAbort: () => true,
        ),
        throwsA(isA<LlmAbortedException>()),
      );

      expect(server.methods, isEmpty);
    });

    test('tool details: file part skipped, 120 cap, failed detail', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final String longText = 'x' * 200;
      final List<Map<String, dynamic>> mixed = <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'file',
          'uri': 'file:///tmp/out.png',
          'mime': 'image/png',
          'name': 'out.png',
        },
        <String, dynamic>{'type': 'text', 'text': longText},
      ];
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(_promptEnvelope('msg_u1')),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_toolInputStarted('ses_1', 'tool_1', 'bash')),
          _sseFrame(_toolSuccess('ses_1', 'tool_1', mixed)),
          _sseFrame(_toolInputStarted('ses_1', 'tool_2', 'edit')),
          _sseFrame(_toolFailed('ses_1', 'tool_2', 'permission denied')),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'do it'),
            _assistantMessage('msg_a1', 'ok'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final OpenCodeTurnOutcome outcome = await client.runTurn(
        config: _config,
        sessionId: 'ses_1',
        text: 'do it',
      );

      expect(outcome.content, 'ok');
      expect(outcome.toolActivities, hasLength(4));
      // bash started, bash success (file part skipped, first text
      // part clipped at 120 characters)...
      expect(outcome.toolActivities[0].tool, 'bash');
      expect(outcome.toolActivities[0].state, 'started');
      expect(outcome.toolActivities[1].tool, 'bash');
      expect(outcome.toolActivities[1].state, 'success');
      expect(outcome.toolActivities[1].detail, longText.substring(0, 120));
      // ...edit started, edit failed with the error message.
      expect(outcome.toolActivities[2].tool, 'edit');
      expect(outcome.toolActivities[2].state, 'started');
      expect(outcome.toolActivities[3].tool, 'edit');
      expect(outcome.toolActivities[3].state, 'failed');
      expect(outcome.toolActivities[3].detail, 'permission denied');
    });
  });

  group('session control', () {
    test('interruptSession: POST interrupt with Basic auth', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        http.Response('', 204),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      await client.interruptSession(config: _config, sessionId: 'ses_1');

      expect(server.methods, <String>['POST']);
      expect(
        server.urls.single,
        'http://127.0.0.1:4096/api/session/ses_1/interrupt',
      );
      expect(server.headerSets.single['authorization'], _basicAuth);
      expect(
        server.headerSets.single['content-type'],
        startsWith('application/json'),
      );
    });

    test('deleteSession: DELETE /api/session/<id>', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        http.Response('', 204),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      await client.deleteSession(config: _config, sessionId: 'ses_1');

      expect(server.methods, <String>['DELETE']);
      expect(server.urls.single, 'http://127.0.0.1:4096/api/session/ses_1');
      expect(server.headerSets.single['authorization'], _basicAuth);
    });
  });
}
