import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';
import 'package:zagents/services/opencode_session_registry.dart';

/// The preset under test: trailing slash on the base URL (must be
/// stripped), a real password and a parseable provider/model pair.
const LlmConfig _config = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
);

/// The persistent preset: same server, plus a conversation key — the
/// transport then reuses ONE server-side session across turns.
const LlmConfig _persistentConfig = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
  conversationKey: 'chat-1',
);

/// Basic auth value the fakes must see on EVERY request:
/// base64('opencode:secret').
const String _basicAuth = 'Basic b3BlbmNvZGU6c2VjcmV0';

const List<Map<String, dynamic>> _messages = <Map<String, dynamic>>[
  <String, dynamic>{'role': 'system', 'content': 'Be terse.'},
  <String, dynamic>{'role': 'user', 'content': 'hi'},
];

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

Map<String, String> _lower(Map<String, String> headers) => <String, String>{
  for (final MapEntry<String, String> e in headers.entries)
    e.key.toLowerCase(): e.value,
};

/// One SSE frame: `data: {json}\n\n`. The `\n\n` terminator is what the
/// transport's parser splits frames on.
String _sseFrame(Map<String, dynamic> envelope) =>
    'data: ${jsonEncode(envelope)}\n\n';

/// The 15s heartbeat frame — comment lines the parser must skip.
const String _sseHeartbeat = ': heartbeat every 15s\n\n';

/// The server.connected envelope every bus connection greets with.
Map<String, dynamic> _connected() => <String, dynamic>{
  'id': 'evt_0',
  'type': 'server.connected',
  'data': <String, dynamic>{'timestamp': '2026-02-01T00:00:00.000Z'},
};

Map<String, dynamic> _evt(String type, Map<String, dynamic> data) =>
    <String, dynamic>{'id': 'evt_1', 'type': type, 'data': data};

Map<String, dynamic> _started(String sessionId) => _evt(
  'session.execution.started',
  <String, dynamic>{'sessionID': sessionId},
);

Map<String, dynamic> _textStarted(String sessionId) =>
    _evt('session.text.started', <String, dynamic>{'sessionID': sessionId});

Map<String, dynamic> _delta(String sessionId, String text) => _evt(
  'session.text.delta',
  <String, dynamic>{'sessionID': sessionId, 'delta': text},
);

Map<String, dynamic> _reasoning(String sessionId, String text) => _evt(
  'session.reasoning.delta',
  <String, dynamic>{'sessionID': sessionId, 'delta': text},
);

Map<String, dynamic> _succeeded(String sessionId) => _evt(
  'session.execution.succeeded',
  <String, dynamic>{'sessionID': sessionId},
);

Map<String, dynamic> _foreignDelta(String text) => _evt(
  'session.text.delta',
  <String, dynamic>{'sessionID': 'ses_other', 'delta': text},
);

/// A scripted SSE response: [frames] (complete frame strings, each
/// already ending in `\n\n`) render as the body; [holdOpen] keeps the
/// stream OPEN after the frames — a mid-turn silent or still-streaming
/// connection no finite body can express. (A failing event endpoint is
/// scripted as a plain `http.Response` with a 500 status instead.)
class _SseStep {
  _SseStep(this.frames, {this.holdOpen = false});

  final List<String> frames;
  final bool holdOpen;

  http.StreamedResponse _response(http.BaseRequest request) {
    if (!holdOpen) {
      return http.StreamedResponse(
        http.ByteStream.fromBytes(utf8.encode(frames.join())),
        200,
        headers: <String, String>{'content-type': 'text/event-stream'},
        request: request,
      );
    }
    // Frames are fed the moment the transport listens; the controller
    // is NEVER closed, so the stream stays open for as long as the turn
    // runs (a mid-turn silent or still-streaming connection).
    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        for (final String frame in frames) {
          controller.add(utf8.encode(frame));
        }
      },
    );
    return http.StreamedResponse(
      controller.stream,
      200,
      headers: <String, String>{'content-type': 'text/event-stream'},
      request: request,
    );
  }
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
/// the `types` filter as REPEATED query parameters in the subscription
/// order — a comma-joined value is invalid on that endpoint.
void _checkEventUrl(String url) {
  final Uri uri = Uri.parse(url);
  expect(uri.path, '/api/event');
  expect(uri.query, isNot(contains(',')));
  expect(uri.queryParametersAll['types'], kOpenCodeEventTypes);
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
  bool completed = true,
  Map<String, dynamic>? tokens,
}) => <String, dynamic>{
  'id': id,
  'time': <String, dynamic>{
    'created': '2026-02-01T00:00:01.000Z',
    if (completed) 'completed': '2026-02-01T00:00:05.000Z',
  },
  'type': 'assistant',
  'model': <String, dynamic>{
    'id': 'claude-sonnet-4-5',
    'providerID': 'anthropic',
  },
  'content': <Map<String, dynamic>>[
    <String, dynamic>{'type': 'reasoning', 'text': 'internal thoughts'},
    <String, dynamic>{'type': 'text', 'text': text},
    <String, dynamic>{
      'type': 'tool',
      'tool': 'read',
      'status': <String, dynamic>{'state': 'completed'},
    },
  ],
  'finish': <String, dynamic>{'reason': 'stop'},
  'tokens': ?tokens,
};

Map<String, dynamic> _idle(String outcome, {String? error}) =>
    <String, dynamic>{
      'id': 'idle_1',
      'type': 'idle',
      'outcome': outcome,
      if (error != null)
        'error': <String, dynamic>{'type': 'unknown', 'message': error},
    };

Map<String, dynamic> _tokens() => <String, dynamic>{
  'input': 12,
  'output': 34,
  'reasoning': 2,
  'cache': <String, dynamic>{'read': 3, 'write': 4},
};

/// The canonical happy-path script: create, prompt, event stream
/// (unavailable — 500, so the turn falls back to the long-poll core),
/// wait (204), message (user + completed assistant + succeeded idle),
/// delete (204).
List<Object> _happySteps({Map<String, dynamic>? tokens}) => <Object>[
  _json(<String, dynamic>{
    'data': <String, dynamic>{'id': 'ses_1', 'title': 'ZAgents'},
  }),
  _json(<String, dynamic>{
    'data': <String, dynamic>{
      'id': 'msg_u1',
      'type': 'user',
      'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
    },
  }),
  http.Response('event stream unavailable', 500),
  http.Response('', 204),
  _json(<String, dynamic>{
    'data': <Map<String, dynamic>>[
      _userMessage('msg_u1', 'System context: Be terse.\n\nUser: hi'),
      _assistantMessage('msg_a1', 'Final answer', tokens: tokens),
      _idle('succeeded'),
    ],
    'cursor': <String, dynamic>{'done': true},
  }),
  http.Response('', 204),
];

void main() {
  group('pure helpers', () {
    test('openCodeBasicAuthHeader: Basic base64 of opencode:<password>', () {
      expect(kOpenCodeUsername, 'opencode');
      expect(openCodeBasicAuthHeader('secret'), 'Basic b3BlbmNvZGU6c2VjcmV0');
      // Empty password still builds a valid header; the server rejects it
      // with 401, which the client translates into the password hint.
      expect(openCodeBasicAuthHeader(''), 'Basic b3BlbmNvZGU6');
      expect(
        openCodeBasicAuthHeader('p@55w0rd!'),
        'Basic b3BlbmNvZGU6cEA1NXcwcmQh',
      );
    });

    test('tryParseOpenCodeModelRef splits on the FIRST slash only', () {
      final OpenCodeModelRef? ref = tryParseOpenCodeModelRef(
        'anthropic/claude-sonnet-4-5',
      );
      expect(ref!.providerID, 'anthropic');
      expect(ref.id, 'claude-sonnet-4-5');
      expect(ref.joined, 'anthropic/claude-sonnet-4-5');
      expect(ref.toJson(), <String, dynamic>{
        'providerID': 'anthropic',
        'id': 'claude-sonnet-4-5',
      });

      final OpenCodeModelRef? nested = tryParseOpenCodeModelRef('a/b/c');
      expect(nested!.providerID, 'a');
      expect(nested.id, 'b/c');

      expect(tryParseOpenCodeModelRef('flatmodel'), isNull);
      expect(tryParseOpenCodeModelRef(''), isNull);
      expect(tryParseOpenCodeModelRef('   '), isNull);
      expect(tryParseOpenCodeModelRef('anthropic/'), isNull);
      expect(tryParseOpenCodeModelRef('/claude'), isNull);
    });

    test('normalizeOpenCodeBase strips trailing slashes, keeps the path', () {
      expect(
        normalizeOpenCodeBase('http://127.0.0.1:4096/'),
        'http://127.0.0.1:4096',
      );
      expect(
        normalizeOpenCodeBase('http://127.0.0.1:4096'),
        'http://127.0.0.1:4096',
      );
      expect(
        normalizeOpenCodeBase(' http://127.0.0.1:4096/// '),
        'http://127.0.0.1:4096',
      );
      // No /api segment is ever appended by normalization.
      expect(
        normalizeOpenCodeBase('http://127.0.0.1:4096'),
        isNot(contains('/api')),
      );
    });

    test('flattenOpenCodePrompt: system, roles and tool results', () {
      expect(
        flattenOpenCodePrompt(<Map<String, dynamic>>[
          <String, dynamic>{'role': 'system', 'content': 'You are ZAgents.'},
          <String, dynamic>{'role': 'user', 'content': 'Read NOTES.md.'},
          <String, dynamic>{
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'Reading it.'},
              <String, dynamic>{'type': 'tool_use', 'id': 't1'},
            ],
          },
          <String, dynamic>{'role': 'tool', 'content': '42 lines'},
          <String, dynamic>{'role': 'user', 'content': 'Summarize.'},
        ]),
        'System context: You are ZAgents.\n\n'
        'User: Read NOTES.md.\n\n'
        'Assistant: Reading it.\n\n'
        'Tool result: 42 lines\n\n'
        'User: Summarize.',
      );
    });

    test('flattenOpenCodePrompt: array content, text parts only', () {
      expect(
        flattenOpenCodePrompt(<Map<String, dynamic>>[
          <String, dynamic>{
            'role': 'user',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'What is in '},
              <String, dynamic>{'type': 'text', 'text': 'this image?'},
              <String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': 'data:image/png;base64,AAAA',
                },
              },
            ],
          },
        ]),
        'User: What is in this image?',
      );
    });

    test('flattenOpenCodePrompt: empty-stringifying messages are dropped', () {
      expect(
        flattenOpenCodePrompt(<Map<String, dynamic>>[
          <String, dynamic>{
            'role': 'user',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': 'data:image/png;base64,AAAA',
                },
              },
            ],
          },
          <String, dynamic>{'role': 'user', 'content': '   '},
          <String, dynamic>{'role': 'user', 'content': 'real question'},
        ]),
        'User: real question',
      );
    });
  });

  group('OpenCodeServeClient.complete (ephemeral)', () {
    test('happy path: create, prompt, fallback, wait, read, delete', () async {
      final _ScriptedServer server = _ScriptedServer(
        _happySteps(tokens: _tokens()),
      );
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      final List<String> deltas = <String>[];

      final AssistantTurn turn = await client.complete(
        config: _config,
        messages: _messages,
        onDelta: deltas.add,
      );

      expect(turn.content, 'Final answer');
      expect(turn.toolCalls, isEmpty);
      expect(turn.usage!.promptTokens, 12);
      expect(turn.usage!.completionTokens, 34);
      // The stream was unavailable, nothing streamed live — the finished
      // text is emitted as ONE delta, the v1.55 behavior.
      expect(deltas, <String>['Final answer']);

      // The six protocol requests in order — the event-bus GET slots in
      // right after the prompt — against the slash-stripped base with
      // the real /api paths.
      expect(server.methods, <String>[
        'POST',
        'POST',
        'GET',
        'POST',
        'GET',
        'DELETE',
      ]);
      expect(server.urls.length, 6);
      expect(server.urls[0], 'http://127.0.0.1:4096/api/session');
      expect(server.urls[1], 'http://127.0.0.1:4096/api/session/ses_1/prompt');
      _checkEventUrl(server.urls[2]);
      expect(
        server.urls[3],
        'http://127.0.0.1:4096/api/experimental/session/ses_1/wait',
      );
      expect(
        server.urls[4],
        'http://127.0.0.1:4096/api/session/ses_1/message'
        '?order=asc&limit=200',
      );
      expect(server.urls[5], 'http://127.0.0.1:4096/api/session/ses_1');

      // Every request carries the Basic auth header; every POST is JSON.
      for (final Map<String, String> headers in server.headerSets) {
        expect(headers['authorization'], _basicAuth);
      }
      for (int i = 0; i < server.methods.length; i++) {
        if (server.methods[i] == 'POST') {
          expect(
            server.headerSets[i]['content-type'],
            startsWith('application/json'),
          );
        }
      }
      // The event request asks for the SSE content type.
      expect(server.headerSets[2]['accept'], 'text/event-stream');

      // Session create: model ref + title. Prompt: ONE flat text string.
      final Map<String, dynamic> createBody =
          jsonDecode(server.bodies[0]) as Map<String, dynamic>;
      expect(createBody['title'], 'ZAgents');
      expect(createBody['model'], <String, dynamic>{
        'providerID': 'anthropic',
        'id': 'claude-sonnet-4-5',
      });
      final Map<String, dynamic> promptBody =
          jsonDecode(server.bodies[1]) as Map<String, dynamic>;
      expect(promptBody.keys.toList(), <String>['text']);
      expect(promptBody['text'], 'System context: Be terse.\n\nUser: hi');
    });

    test('ephemeral: live SSE deltas stream; session still deleted', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1', 'title': 'ZAgents'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{
            'id': 'msg_u1',
            'type': 'user',
            'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
          },
        }),
        // The live bus: connected → started → two deltas → succeeded.
        _SseStep(<String>[
          _sseHeartbeat,
          _sseFrame(_connected()),
          _sseFrame(_started('ses_1')),
          _sseFrame(_textStarted('ses_1')), // bookkeeping, ignored
          _sseFrame(_delta('ses_1', 'Hel')),
          _sseFrame(_reasoning('ses_1', 'internal thoughts')), // dropped
          _sseFrame(_delta('ses_1', 'lo!')),
          _sseFrame(_foreignDelta('not our session')), // routed out
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'System context: Be terse.\n\nUser: hi'),
            _assistantMessage('msg_a1', 'Hello!', tokens: _tokens()),
            _idle('succeeded'),
          ],
        }),
        http.Response('', 204), // delete
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      final List<String> deltas = <String>[];

      final AssistantTurn turn = await client.complete(
        config: _config,
        messages: _messages,
        onDelta: deltas.add,
      );

      expect(turn.content, 'Hello!');
      expect(turn.usage!.completionTokens, 34);
      // Live tokens only — the finished text is never re-emitted once
      // the turn streamed live.
      expect(deltas, <String>['Hel', 'lo!']);
      // The terminal event answered the run: no long-poll wait, no
      // second read — and the ephemeral session is still deleted.
      expect(server.urls.where((String u) => u.endsWith('/wait')), isEmpty);
      expect(server.methods.last, 'DELETE');
    });

    test('wait race: a read without a new assistant waits again', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        http.Response('event stream unavailable', 500),
        http.Response('', 204), // wait #1 (the ~5ms flip race: 204 at once)
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[_userMessage('msg_u1', 'prompt')],
        }),
        http.Response('', 204), // wait #2
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'prompt'),
            _assistantMessage('msg_a1', 'After the race'),
            _idle('succeeded'),
          ],
        }),
        http.Response('', 204), // delete
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final AssistantTurn turn = await client.complete(
        config: _config,
        messages: _messages,
      );

      expect(turn.content, 'After the race');
      expect(
        server.urls.where((String u) => u.endsWith('/wait')),
        hasLength(2),
      );
      expect(server.urls.last, 'http://127.0.0.1:4096/api/session/ses_1');
      expect(server.methods, <String>[
        'POST',
        'POST',
        'GET',
        'POST',
        'GET',
        'POST',
        'GET',
        'DELETE',
      ]);
    });

    test('failed idle outcome surfaces the server error message', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        http.Response('event stream unavailable', 500),
        http.Response('', 204),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'prompt'),
            _idle('failed', error: 'model provider timed out'),
          ],
        }),
        http.Response('', 204),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      await expectLater(
        client.complete(config: _config, messages: _messages),
        throwsA(
          isA<LlmException>()
              .having(
                (LlmException e) => e.message,
                'message',
                'OpenCode Serve: model provider timed out',
              )
              .having((LlmException e) => e.statusCode, 'statusCode', isNull),
        ),
      );
      // The session is still cleaned up after the failure.
      expect(server.methods.last, 'DELETE');
    });

    test('401 translates to the wrong-password hint (permanent)', () async {
      final _ScriptedServer server = _ScriptedServer(<http.Response>[
        _json(<String, dynamic>{
          '_tag': 'UnauthorizedError',
          'message': 'Authentication required',
        }, status: 401),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      Object? thrown;
      try {
        await client.complete(config: _config, messages: _messages);
      } catch (e) {
        thrown = e;
      }
      final LlmException? error = thrown is LlmException ? thrown : null;
      expect(error, isNotNull);
      expect(
        error!.message,
        'OpenCode Serve: wrong password (OPENCODE_PASSWORD on the server).',
      );
      expect(error.statusCode, 401);
      expect(isRetryableLlmError(error), isFalse);
      // No session existed, so there is nothing to delete either.
      expect(server.methods, <String>['POST']);
    });

    test('abort mid-run: interrupt, partial text, session cleanup', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        _json(<String, dynamic>{'interrupted': true}),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'prompt'),
            _assistantMessage('msg_a1', 'partial text', completed: false),
          ],
        }),
        http.Response('', 204), // delete
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      // shouldAbort flips to true on the third poll — after the prompt
      // was posted, before the event stream opens.
      int polls = 0;
      bool shouldAbort() => ++polls >= 3;

      await expectLater(
        client.complete(
          config: _config,
          messages: _messages,
          shouldAbort: shouldAbort,
        ),
        throwsA(
          isA<LlmAbortedException>().having(
            (LlmAbortedException e) => e.partialContent,
            'partialContent',
            'partial text',
          ),
        ),
      );

      // Interrupt WAS sent before the partial read, and the session was
      // still deleted.
      expect(
        server.urls[2],
        'http://127.0.0.1:4096/api/session/ses_1/interrupt',
      );
      expect(server.methods[2], 'POST');
      expect(server.methods.last, 'DELETE');
    });

    test('empty model creates the session WITHOUT a model key', () async {
      final _ScriptedServer server = _ScriptedServer(_happySteps());
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final AssistantTurn turn = await client.complete(
        config: const LlmConfig(
          baseUrl: 'http://127.0.0.1:4096',
          apiKey: 'secret',
          model: '',
        ),
        messages: _messages,
      );

      expect(turn.content, 'Final answer');
      final Map<String, dynamic> createBody =
          jsonDecode(server.bodies[0]) as Map<String, dynamic>;
      expect(createBody.containsKey('model'), isFalse);
      expect(createBody['title'], 'ZAgents');
    });

    test('timeouts translate to a retryable timeout LlmException', () async {
      final Duration saved = OpenCodeServeClient.requestTimeout;
      OpenCodeServeClient.requestTimeout = const Duration(milliseconds: 5);
      try {
        final http.Client slow = MockClient((http.Request request) async {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          return _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'ses_1'},
          });
        });
        final OpenCodeServeClient client = OpenCodeServeClient(client: slow);

        Object? thrown;
        try {
          await client.complete(config: _config, messages: _messages);
        } catch (e) {
          thrown = e;
        }
        final LlmException? error = thrown is LlmException ? thrown : null;
        expect(error, isNotNull);
        expect(error!.message, 'OpenCode Serve: request timeout.');
        expect(error.statusCode, isNull);
        // The message-based retry heuristic must classify it retryable.
        expect(isRetryableLlmError(error), isTrue);
      } finally {
        OpenCodeServeClient.requestTimeout = saved;
      }
    });

    test('network failures become a retryable connection error', () async {
      final http.Client dead = MockClient((http.Request request) async {
        throw const SocketException('connection refused');
      });
      final OpenCodeServeClient client = OpenCodeServeClient(client: dead);

      Object? thrown;
      try {
        await client.complete(config: _config, messages: _messages);
      } catch (e) {
        thrown = e;
      }
      final LlmException? error = thrown is LlmException ? thrown : null;
      expect(error, isNotNull);
      expect(
        error!.message,
        startsWith(
          'Could not connect to the OpenCode Serve server '
          'at http://127.0.0.1:4096',
        ),
      );
      expect(isRetryableLlmError(error), isTrue);
    });
  });

  group('OpenCodeServeClient.complete (SSE fallbacks)', () {
    test('event endpoint 500: the long-poll path still answers', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        http.Response('event stream unavailable', 500),
        http.Response('', 204), // wait
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'prompt'),
            _assistantMessage('msg_a1', 'Waited out.'),
            _idle('succeeded'),
          ],
        }),
        http.Response('', 204), // delete
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final AssistantTurn turn = await client.complete(
        config: _config,
        messages: _messages,
      );

      expect(turn.content, 'Waited out.');
      expect(server.urls.where((String u) => u.endsWith('/wait')), isNotEmpty);
      expect(server.methods.last, 'DELETE');
    });

    test('a silent mid-turn stream trips the idle watchdog', () async {
      final Duration savedIdle = OpenCodeServeClient.streamIdleTimeout;
      final Duration savedAbort = OpenCodeServeClient.abortPollInterval;
      OpenCodeServeClient.streamIdleTimeout = const Duration(milliseconds: 60);
      OpenCodeServeClient.abortPollInterval = const Duration(milliseconds: 10);
      try {
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'ses_1'},
          }),
          _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
          }),
          // The stream opens, streams one delta… then goes silent and
          // stays open — dead past the (shortened) watchdog.
          _SseStep(<String>[
            _sseFrame(_connected()),
            _sseFrame(_delta('ses_1', 'Half')),
          ], holdOpen: true),
          http.Response('', 204), // wait
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_u1', 'prompt'),
              _assistantMessage('msg_a1', 'Full answer'),
              _idle('succeeded'),
            ],
          }),
          http.Response('', 204), // delete
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );
        final List<String> deltas = <String>[];

        final AssistantTurn turn = await client.complete(
          config: _config,
          messages: _messages,
          onDelta: deltas.add,
        );

        expect(turn.content, 'Full answer');
        // The live half streamed; the finished text is NOT re-emitted
        // even though the turn fell back mid-way.
        expect(deltas, <String>['Half']);
        expect(
          server.urls.where((String u) => u.endsWith('/wait')),
          isNotEmpty,
        );
        expect(server.methods.last, 'DELETE');
      } finally {
        OpenCodeServeClient.streamIdleTimeout = savedIdle;
        OpenCodeServeClient.abortPollInterval = savedAbort;
      }
    });

    test(
      'fast path: no execution.started within the probe delay answers',
      () async {
        final Duration savedProbe = OpenCodeServeClient.fastProbeDelay;
        final Duration savedAbort = OpenCodeServeClient.abortPollInterval;
        OpenCodeServeClient.fastProbeDelay = const Duration(milliseconds: 40);
        OpenCodeServeClient.abortPollInterval = const Duration(
          milliseconds: 10,
        );
        try {
          final _ScriptedServer server = _ScriptedServer(<Object>[
            _json(<String, dynamic>{
              'data': <String, dynamic>{'id': 'ses_1'},
            }),
            _json(<String, dynamic>{
              'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
            }),
            // The stream opens (and stays open) but never says the run
            // started: it finished BEFORE the attach — the bus does not
            // replay past events.
            _SseStep(<String>[_sseFrame(_connected())], holdOpen: true),
            _json(<String, dynamic>{
              'data': <Map<String, dynamic>>[
                _userMessage('msg_u1', 'prompt'),
                _assistantMessage('msg_a1', 'Already done.'),
                _idle('succeeded'),
              ],
            }),
            http.Response('', 204), // delete
          ]);
          final OpenCodeServeClient client = OpenCodeServeClient(
            client: server.asClient,
          );
          final List<String> deltas = <String>[];

          final AssistantTurn turn = await client.complete(
            config: _config,
            messages: _messages,
            onDelta: deltas.add,
          );

          expect(turn.content, 'Already done.');
          // Nothing streamed live — the finished text is the ONE delta.
          expect(deltas, <String>['Already done.']);
          // Exactly ONE message read (the probe), never a wait round, and
          // the ephemeral session is still deleted.
          expect(
            server.urls.where((String u) => u.contains('/message')),
            hasLength(1),
          );
          expect(server.urls.where((String u) => u.endsWith('/wait')), isEmpty);
          expect(server.methods.last, 'DELETE');
        } finally {
          OpenCodeServeClient.fastProbeDelay = savedProbe;
          OpenCodeServeClient.abortPollInterval = savedAbort;
        }
      },
    );
  });

  group('OpenCodeServeClient.complete (persistent sessions)', () {
    test('happy path: one create, live deltas, registry, no delete', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        // Turn 1: fresh conversation key → create (untitled) → prompt.
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{
            'id': 'msg_u1',
            'type': 'user',
            'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
          },
        }),
        // The live bus, with everything the parser must survive.
        _SseStep(<String>[
          _sseHeartbeat,
          _sseFrame(_connected()),
          _sseFrame(_started('ses_1')),
          _sseFrame(_textStarted('ses_1')), // bookkeeping, ignored
          _sseFrame(_delta('ses_1', 'Hel')),
          _sseFrame(_reasoning('ses_1', 'internal thoughts')), // dropped
          _sseFrame(_delta('ses_1', 'lo!')),
          _sseFrame(_foreignDelta('not our session')), // routed out
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Hello!', tokens: _tokens()),
            _idle('succeeded'),
          ],
        }),
        // Turn 2: the remembered session — prompt + stream + read only.
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u2', 'type': 'user'},
        }),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_started('ses_1')),
          _sseFrame(_delta('ses_1', 'Hel2')),
          _sseFrame(_delta('ses_1', 'lo2!')),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Hello!'),
            _userMessage('msg_u2', 'hi again'),
            _assistantMessage('msg_a2', 'Hello again!'),
            _idle('succeeded'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      final List<String> deltas = <String>[];

      final AssistantTurn first = await client.complete(
        config: _persistentConfig,
        messages: _messages,
        onDelta: deltas.add,
      );
      expect(first.content, 'Hello!');
      expect(first.usage!.promptTokens, 12);

      // The SECOND turn on the same key and client: the registry hands
      // back the session — no new create, no model reconcile.
      final AssistantTurn second = await client.complete(
        config: _persistentConfig,
        messages: <Map<String, dynamic>>[
          <String, dynamic>{'role': 'user', 'content': 'hi again'},
        ],
        onDelta: deltas.add,
      );
      expect(second.content, 'Hello again!');

      // Live deltas streamed both turns — nothing re-emitted at the end.
      expect(deltas, <String>['Hel', 'lo!', 'Hel2', 'lo2!']);

      // Exactly ONE session create across both turns, never a wait (the
      // terminal event answered each run) — and NO delete: the session
      // must survive the turn.
      expect(
        server.urls.where(
          (String u) => u == 'http://127.0.0.1:4096/api/session',
        ),
        hasLength(1),
      );
      expect(server.urls.where((String u) => u.endsWith('/wait')), isEmpty);
      expect(server.methods.contains('DELETE'), isFalse);

      // The registry binds the key to the session, with the create's
      // provider/model pair.
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      final OpenCodeSessionEntry? entry = await registry.find('chat-1');
      expect(entry?.sessionId, 'ses_1');
      expect(entry?.providerId, 'anthropic');
      expect(entry?.modelId, 'claude-sonnet-4-5');

      // The persistent create body carries the model ONLY for the
      // classic fields (the server generates the title itself from
      // the first message, exactly like it does for the official
      // client) — plus the v1.65.0 control-mode ruleset in both wire
      // shapes (the default fullControl allow-all).
      final Map<String, dynamic> createBody =
          jsonDecode(server.bodies[0]) as Map<String, dynamic>;
      expect(createBody.keys, <String>['model', 'permissions', 'permission']);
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

      // The prompt is ONLY the new user message — no flattening, no
      // system context, on either turn.
      final Map<String, dynamic> promptBody =
          jsonDecode(server.bodies[1]) as Map<String, dynamic>;
      expect(promptBody, <String, dynamic>{'text': 'hi'});
      final Map<String, dynamic> promptBody2 =
          jsonDecode(server.bodies[4]) as Map<String, dynamic>;
      expect(promptBody2, <String, dynamic>{'text': 'hi again'});
    });

    test(
      'per-chat isolation: every conversation key gets its OWN session',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        const LlmConfig chat2Config = LlmConfig(
          baseUrl: 'http://127.0.0.1:4096/',
          apiKey: 'secret',
          model: 'anthropic/claude-sonnet-4-5',
          conversationKey: 'chat-2',
        );
        final _ScriptedServer server = _ScriptedServer(<Object>[
          // Chat A, turn 1: a fresh key → its own session ses_a.
          _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'ses_a'},
          }),
          _json(<String, dynamic>{
            'data': <String, dynamic>{
              'id': 'msg_ua',
              'type': 'user',
              'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
            },
          }),
          _SseStep(<String>[
            _sseFrame(_connected()),
            _sseFrame(_started('ses_a')),
            _sseFrame(_delta('ses_a', 'Hel')),
            _sseFrame(_delta('ses_a', 'lo!')),
            _sseFrame(_succeeded('ses_a')),
          ]),
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_ua', 'hi'),
              _assistantMessage('msg_aa', 'Hello!', tokens: _tokens()),
              _idle('succeeded'),
            ],
          }),
          // Chat B, turn 1: a DIFFERENT key → its own session ses_b, never
          // ses_a, no matter that both run on the same client.
          _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'ses_b'},
          }),
          _json(<String, dynamic>{
            'data': <String, dynamic>{
              'id': 'msg_ub',
              'type': 'user',
              'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
            },
          }),
          _SseStep(<String>[
            _sseFrame(_connected()),
            _sseFrame(_started('ses_b')),
            _sseFrame(_delta('ses_b', 'Bon')),
            _sseFrame(_delta('ses_b', 'jour!')),
            _sseFrame(_succeeded('ses_b')),
          ]),
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_ub', 'salut'),
              _assistantMessage('msg_ab', 'Bonjour!', tokens: _tokens()),
              _idle('succeeded'),
            ],
          }),
          // Chat A, turn 2: back on the first key — reuses ses_a, so a
          // third create must never happen.
          _json(<String, dynamic>{
            'data': <String, dynamic>{
              'id': 'msg_ua2',
              'type': 'user',
              'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
            },
          }),
          _SseStep(<String>[
            _sseFrame(_connected()),
            _sseFrame(_started('ses_a')),
            _sseFrame(_delta('ses_a', 'Age')),
            _sseFrame(_delta('ses_a', 'ain!')),
            _sseFrame(_succeeded('ses_a')),
          ]),
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_ua', 'hi'),
              _assistantMessage('msg_aa', 'Hello!'),
              _userMessage('msg_ua2', 'again'),
              _assistantMessage('msg_aa2', 'Hello again!', tokens: _tokens()),
              _idle('succeeded'),
            ],
          }),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );

        final AssistantTurn a1 = await client.complete(
          config: _persistentConfig,
          messages: _messages,
        );
        expect(a1.content, 'Hello!');

        final AssistantTurn b1 = await client.complete(
          config: chat2Config,
          messages: <Map<String, dynamic>>[
            <String, dynamic>{'role': 'user', 'content': 'salut'},
          ],
        );
        expect(b1.content, 'Bonjour!');

        final AssistantTurn a2 = await client.complete(
          config: _persistentConfig,
          messages: <Map<String, dynamic>>[
            <String, dynamic>{'role': 'user', 'content': 'again'},
          ],
        );
        expect(a2.content, 'Hello again!');

        // Exactly TWO creates — one per chat; chat A's second turn reused
        // its own session instead of creating a third.
        expect(
          server.urls.where(
            (String u) => u == 'http://127.0.0.1:4096/api/session',
          ),
          hasLength(2),
        );
        // Every chat prompted into ITS OWN session id only.
        const String promptUrlA =
            'http://127.0.0.1:4096/api/session/ses_a/prompt';
        const String promptUrlB =
            'http://127.0.0.1:4096/api/session/ses_b/prompt';
        expect(server.urls.where((String u) => u == promptUrlA), hasLength(2));
        expect(server.urls.where((String u) => u == promptUrlB), hasLength(1));

        // The registry binds each chat key to its OWN, distinct session —
        // the per-chat separation the whole feature exists for.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        final OpenCodeSessionEntry? entryA = await registry.find('chat-1');
        final OpenCodeSessionEntry? entryB = await registry.find('chat-2');
        expect(entryA?.sessionId, 'ses_a');
        expect(entryB?.sessionId, 'ses_b');
        expect(entryA!.sessionId, isNot(entryB!.sessionId));

        // Persistent sessions are never deleted while their chats live.
        expect(server.methods.contains('DELETE'), isFalse);
      },
    );

    test(
      'model reconcile: stored model differs → POST model before prompt',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          OpenCodeSessionRegistry.kPrefsKey:
              '{"chat-1":{"sessionId":"ses_1",'
              '"providerId":"anthropic","modelId":"old-model"}}',
        });
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _json(<String, dynamic>{
            'data': <String, dynamic>{'model': <String, dynamic>{}},
          }),
          _json(<String, dynamic>{
            'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
          }),
          _SseStep(<String>[
            _sseFrame(_connected()),
            _sseFrame(_started('ses_1')),
            _sseFrame(_succeeded('ses_1')),
          ]),
          _json(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_u1', 'hi'),
              _assistantMessage('msg_a1', 'Reconciled!'),
              _idle('succeeded'),
            ],
          }),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );

        final AssistantTurn turn = await client.complete(
          config: _persistentConfig,
          messages: _messages,
        );

        expect(turn.content, 'Reconciled!');
        // The reconcile POST landed BEFORE the prompt, carrying the new
        // model ref in the server's wire shape.
        expect(server.methods[0], 'POST');
        expect(server.urls[0], 'http://127.0.0.1:4096/api/session/ses_1/model');
        expect(jsonDecode(server.bodies[0]), <String, dynamic>{
          'model': <String, dynamic>{
            'providerID': 'anthropic',
            'id': 'claude-sonnet-4-5',
          },
        });
        expect(
          server.urls[1],
          'http://127.0.0.1:4096/api/session/ses_1/prompt',
        );
        // No create, no delete — pure reuse.
        expect(server.methods.contains('DELETE'), isFalse);
        // The registry remembers the reconciled model afterwards.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        expect((await registry.find('chat-1'))?.modelId, 'claude-sonnet-4-5');
      },
    );

    test('404 self-heal: forget, fresh session, retry once', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey:
            '{"chat-1":{"sessionId":"ses_dead",'
            '"providerId":"anthropic","modelId":"claude-sonnet-4-5"}}',
      });
      final _ScriptedServer server = _ScriptedServer(<Object>[
        // Turn 1: the remembered session's prompt 404s — the server was
        // restarted and lost it.
        _json(<String, dynamic>{'message': 'session not found'}, status: 404),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_2'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_started('ses_2')),
          _sseFrame(_succeeded('ses_2')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Healed.'),
            _idle('succeeded'),
          ],
        }),
        // Turn 2: the healed binding vanishes too — self-heal again.
        _json(<String, dynamic>{'message': 'session not found'}, status: 404),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_3'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u2', 'type': 'user'},
        }),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_started('ses_3')),
          _sseFrame(_succeeded('ses_3')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u2', 'again'),
            _assistantMessage('msg_a2', 'Healed twice.'),
            _idle('succeeded'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final AssistantTurn first = await client.complete(
        config: _persistentConfig,
        messages: _messages,
      );
      expect(first.content, 'Healed.');

      final AssistantTurn second = await client.complete(
        config: _persistentConfig,
        messages: <Map<String, dynamic>>[
          <String, dynamic>{'role': 'user', 'content': 'again'},
        ],
      );
      expect(second.content, 'Healed twice.');

      // TWO creates total (both self-heals) and no deletes.
      expect(
        server.urls.where(
          (String u) => u == 'http://127.0.0.1:4096/api/session',
        ),
        hasLength(2),
      );
      expect(server.methods.contains('DELETE'), isFalse);
      // The registry ended on the newest session.
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      expect((await registry.find('chat-1'))?.sessionId, 'ses_3');
    });

    test('prompt body: text parts joined, data: images as files', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_started('ses_1')),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'see image'),
            _assistantMessage('msg_a1', 'It is a cat.'),
            _idle('succeeded'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final AssistantTurn turn = await client.complete(
        config: _persistentConfig,
        messages: <Map<String, dynamic>>[
          <String, dynamic>{'role': 'system', 'content': 'Be terse.'},
          <String, dynamic>{
            'role': 'user',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'see image'},
              <String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': 'data:image/png;base64,AAA',
                },
              },
              <String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': 'https://cdn.example.com/cat.png',
                },
              },
              <String, dynamic>{
                'type': 'image_url',
                'image_url': 'data:image/jpeg;base64,BBB',
              },
            ],
          },
        ],
      );

      expect(turn.content, 'It is a cat.');
      final Map<String, dynamic> promptBody =
          jsonDecode(server.bodies[1]) as Map<String, dynamic>;
      expect(promptBody['text'], 'see image');
      // Exactly the two data: URIs ship as files — the remote URL is
      // skipped (both map-shaped and bare-string image_url forms read).
      expect(promptBody['files'], <Map<String, dynamic>>[
        <String, dynamic>{'uri': 'data:image/png;base64,AAA'},
        <String, dynamic>{'uri': 'data:image/jpeg;base64,BBB'},
      ]);
      expect(promptBody.keys, <String>['text', 'files']);
    });

    test('abort after the prompt: interrupt + partial, session kept', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        _json(<String, dynamic>{'interrupted': true}),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'partial text', completed: false),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      int polls = 0;

      await expectLater(
        client.complete(
          config: _persistentConfig,
          messages: _messages,
          shouldAbort: () => ++polls >= 3,
        ),
        throwsA(
          isA<LlmAbortedException>().having(
            (LlmAbortedException e) => e.partialContent,
            'partialContent',
            'partial text',
          ),
        ),
      );

      // Interrupt + partial read — and NO delete: the persistent
      // session outlives the aborted turn.
      expect(
        server.urls[2],
        'http://127.0.0.1:4096/api/session/ses_1/interrupt',
      );
      expect(server.methods.contains('DELETE'), isFalse);
    });

    test('abort during the live stream: cancel, interrupt, partial', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        // One live delta, then the stream stays open — the abort must
        // cancel the subscription instead of waiting it out.
        _SseStep(<String>[
          _sseFrame(_delta('ses_1', 'partial ')),
        ], holdOpen: true),
        _json(<String, dynamic>{'interrupted': true}),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'partial answer', completed: false),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );
      bool abort = false;
      final List<String> deltas = <String>[];

      await expectLater(
        client.complete(
          config: _persistentConfig,
          messages: _messages,
          onDelta: (String delta) {
            deltas.add(delta);
            abort = true;
          },
          shouldAbort: () => abort,
        ),
        throwsA(
          isA<LlmAbortedException>().having(
            (LlmAbortedException e) => e.partialContent,
            'partialContent',
            'partial answer',
          ),
        ),
      );

      // The live delta made it out before the abort; the interrupt +
      // partial read followed; no delete.
      expect(deltas, <String>['partial ']);
      expect(
        server.urls[3],
        'http://127.0.0.1:4096/api/session/ses_1/interrupt',
      );
      expect(server.methods.contains('DELETE'), isFalse);
    });
  });

  group('OpenCodeServeClient.probeVersion', () {
    test('reads the version from /api/info with Basic auth', () async {
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'version': '2.5.1',
          'experiments': <String, dynamic>{},
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: server.asClient,
      );

      final String? version = await client.probeVersion(
        baseUrl: 'http://127.0.0.1:4096/',
        password: 'secret',
      );

      expect(version, '2.5.1');
      expect(server.urls.single, 'http://127.0.0.1:4096/api/info');
      expect(server.headerSets.single['authorization'], _basicAuth);
    });

    test('answers null for auth failures and unreachable servers', () async {
      final _ScriptedServer unauthorized = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'message': 'Authentication required',
        }, status: 401),
      ]);
      final OpenCodeServeClient refusing = OpenCodeServeClient(
        client: unauthorized.asClient,
      );
      expect(
        await refusing.probeVersion(
          baseUrl: 'http://127.0.0.1:4096',
          password: 'wrong',
        ),
        isNull,
      );

      final http.Client dead = MockClient((http.Request request) async {
        throw const SocketException('connection refused');
      });
      final OpenCodeServeClient unreachable = OpenCodeServeClient(client: dead);
      expect(
        await unreachable.probeVersion(
          baseUrl: 'http://127.0.0.1:4096',
          password: 'secret',
        ),
        isNull,
      );
    });
  });

  group('forgetOpenCodeSession', () {
    test('deletes the remembered session and drops the binding', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey: '{"chat-1":{"sessionId":"ses_9"}}',
      });
      final _ScriptedServer server = _ScriptedServer(<Object>[
        http.Response('', 204),
      ]);

      await forgetOpenCodeSession(
        'chat-1',
        baseUrl: 'http://127.0.0.1:4096',
        password: 'secret',
        client: server.asClient,
      );

      // One DELETE against the remembered session, Basic auth on it.
      expect(server.methods, <String>['DELETE']);
      expect(server.urls.single, 'http://127.0.0.1:4096/api/session/ses_9');
      expect(server.headerSets.single['authorization'], _basicAuth);
      // The binding is gone from the store.
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      expect(await registry.find('chat-1'), isNull);
    });

    test('never throws when the DELETE fails; still forgets', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey: '{"chat-1":{"sessionId":"ses_9"}}',
      });
      final _ScriptedServer server = _ScriptedServer(<Object>[
        http.Response('boom', 500),
      ]);

      await expectLater(
        forgetOpenCodeSession(
          'chat-1',
          baseUrl: 'http://127.0.0.1:4096',
          password: 'secret',
          client: server.asClient,
        ),
        completes,
      );

      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      expect(await registry.find('chat-1'), isNull);
    });

    test('unknown conversation key: no request, no throw', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[]);

      await expectLater(
        forgetOpenCodeSession(
          'chat-none',
          baseUrl: 'http://127.0.0.1:4096',
          password: 'secret',
          client: server.asClient,
        ),
        completes,
      );

      expect(server.methods, isEmpty);
    });

    test('uses the ambient endpoint recorded by the last turn', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      // One persistent turn first: it saves the binding AND records the
      // endpoint the cleanup later relies on.
      final _ScriptedServer turnServer = _ScriptedServer(<Object>[
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_1'},
        }),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        _SseStep(<String>[
          _sseFrame(_connected()),
          _sseFrame(_succeeded('ses_1')),
        ]),
        _json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Hello!'),
            _idle('succeeded'),
          ],
        }),
      ]);
      final OpenCodeServeClient client = OpenCodeServeClient(
        client: turnServer.asClient,
      );
      await client.complete(config: _persistentConfig, messages: _messages);

      // No explicit endpoint — the statics the turn recorded answer.
      final _ScriptedServer forgetServer = _ScriptedServer(<Object>[
        http.Response('', 204),
      ]);
      await forgetOpenCodeSession('chat-1', client: forgetServer.asClient);

      expect(
        forgetServer.urls.single,
        'http://127.0.0.1:4096/api/session/ses_1',
      );
      expect(forgetServer.headerSets.single['authorization'], _basicAuth);
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      expect(await registry.find('chat-1'), isNull);
    });
  });
}
