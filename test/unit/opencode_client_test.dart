import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';

/// The preset under test: trailing slash on the base URL (must be
/// stripped), a real password and a parseable provider/model pair.
const LlmConfig _config = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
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

/// A fake OpenCode Serve answering a FIXED sequence of responses while
/// recording every request (method, URL, headers, body) as seen by the
/// transport. Overflow requests are answered 500 so the request-count
/// and sequence assertions stay the primary failure signal.
class _ScriptedServer {
  _ScriptedServer(this._steps);

  final List<http.Response> _steps;

  final List<String> methods = <String>[];
  final List<String> urls = <String>[];
  final List<Map<String, String>> headerSets = <Map<String, String>>[];
  final List<String> bodies = <String>[];
  int _index = 0;

  Future<http.Response> _handle(http.Request request) {
    methods.add(request.method);
    urls.add(request.url.toString());
    headerSets.add(_lower(request.headers));
    bodies.add(request.body);
    if (_index >= _steps.length) {
      return Future<http.Response>.value(
        http.Response('unexpected request overflow', 500),
      );
    }
    return Future<http.Response>.value(_steps[_index++]);
  }

  http.Client get asClient => MockClient(_handle);
}

Map<String, dynamic> _userMessage(String id, String text) =>
    <String, dynamic>{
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
  if (tokens != null) 'tokens': tokens,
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

/// The canonical happy-path script: create, prompt, wait (204), message
/// (user + completed assistant + succeeded idle), delete (204).
List<http.Response> _happySteps({Map<String, dynamic>? tokens}) =>
    <http.Response>[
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

  group('OpenCodeServeClient.complete', () {
    test('happy path: create, prompt, wait, read, delete end to end', () async {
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
      // v1 surfaces the finished text as ONE delta (no SSE polling).
      expect(deltas, <String>['Final answer']);

      // Exactly the five protocol requests, in order, against the
      // slash-stripped base with the real /api paths.
      expect(server.methods, <String>['POST', 'POST', 'POST', 'GET', 'DELETE']);
      expect(server.urls, <String>[
        'http://127.0.0.1:4096/api/session',
        'http://127.0.0.1:4096/api/session/ses_1/prompt',
        'http://127.0.0.1:4096/api/experimental/session/ses_1/wait',
        'http://127.0.0.1:4096/api/session/ses_1/message?order=asc&limit=200',
        'http://127.0.0.1:4096/api/session/ses_1',
      ]);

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

    test('wait race: a read without a new assistant waits again', () async {
      final _ScriptedServer server = _ScriptedServer(<http.Response>[
        _json(<String, dynamic>{'data': <String, dynamic>{'id': 'ses_1'}}),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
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
        'POST',
        'GET',
        'POST',
        'GET',
        'DELETE',
      ]);
    });

    test('failed idle outcome surfaces the server error message', () async {
      final _ScriptedServer server = _ScriptedServer(<http.Response>[
        _json(<String, dynamic>{'data': <String, dynamic>{'id': 'ses_1'}}),
        _json(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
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
      final _ScriptedServer server = _ScriptedServer(<http.Response>[
        _json(<String, dynamic>{'data': <String, dynamic>{'id': 'ses_1'}}),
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
      // was posted, in the middle of the run.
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

  group('OpenCodeServeClient.probeVersion', () {
    test('reads the version from /api/info with Basic auth', () async {
      final _ScriptedServer server = _ScriptedServer(<http.Response>[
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
      final _ScriptedServer unauthorized = _ScriptedServer(
        <http.Response>[
          _json(
            <String, dynamic>{'message': 'Authentication required'},
            status: 401,
          ),
        ],
      );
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
      final OpenCodeServeClient unreachable = OpenCodeServeClient(
        client: dead,
      );
      expect(
        await unreachable.probeVersion(
          baseUrl: 'http://127.0.0.1:4096',
          password: 'secret',
        ),
        isNull,
      );
    });
  });
}
