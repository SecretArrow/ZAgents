import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/services/agentrouter_client.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/model_catalog.dart';
import 'package:zagents/services/opencode_client.dart';
import 'package:zagents/services/opencode_session_registry.dart';

import '../support/test_doubles.dart';

// v1.55.0 OpenCode Serve provider — the integration surface that has to
// survive every future change, checked end to end here:
// * preset order (OpenCode Serve must lead the provider picker) and the
//   engine/model defaults that make the preset work from day one;
// * engine name parsing (persisted settings and catalog routing);
// * the /api/model catalog transport (Basic auth + the cold-location
//   empty-retry quirk) with the legacy /models path guarded;
// * the DI client switch (llmClientProvider);
// * the localized URL/password field hints.
// v1.56.0 adds the persistent-chat integration: the conversationKey config
// field, one server session per chat reused across turns, delete-chat
// cleanup (forgetOpenCodeSession) and the registry binding — the transport
// internals stay owned by opencode_client_test.dart.

/// Basic auth value the OpenCode Serve catalog transport must send:
/// 'Basic ' + base64('opencode:secret') — computed here so the test
/// checks the FORMAT itself, not the production helper.
final String _basicAuthSecret = 'Basic ${base64Encode(_secretBytes)}';

/// Password bytes kept in a separate declaration so the expected header
/// never relies on same-quote interpolation nesting.
const List<int> _secretBytes = <int>[
  0x6f,
  0x70,
  0x65,
  0x6e,
  0x63,
  0x6f,
  0x64,
  0x65,
  0x3a,
  0x73,
  0x65,
  0x63,
  0x72,
  0x65,
  0x74,
];

/// A `GET /api/model` payload entry as OpenCode Serve ships it.
Map<String, dynamic> _modelInfo() => <String, dynamic>{
  'id': 'claude-sonnet-4-5',
  'providerID': 'anthropic',
  'name': 'Claude Sonnet 4.5',
  'capabilities': <String, dynamic>{'tools': true},
  'limit': <String, dynamic>{'context': 200000},
};

http.StreamedResponse _jsonResponse(Object body, {int status = 200}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );

/// One SSE frame: `data: {json}\n\n` — the `\n\n` terminator is what the
/// transport's parser splits frames on.
String _sseFrame(String type, Map<String, dynamic> data) =>
    'data: ${jsonEncode(<String, dynamic>{'type': type, 'data': data})}\n\n';

/// A fully buffered event-stream response: the frames render as one body
/// chunk, so the transport parses them without any timing dependency.
http.StreamedResponse _sseStep(List<String> frames) => http.StreamedResponse(
  http.ByteStream.fromBytes(utf8.encode(frames.join())),
  200,
  headers: <String, String>{'content-type': 'text/event-stream'},
);

/// A scripted OpenCode Serve answering a FIXED sequence of steps while
/// recording every request (method + URL) as the transport issues it. A
/// step is either a buffered [http.StreamedResponse] (built via
/// [_jsonResponse]) or a `List<String>` of SSE frames (served via
/// [_sseStep]). Overflow requests are answered 500 so the request-count
/// and sequence assertions stay the primary failure signal.
class _ScriptedServer {
  _ScriptedServer(this._steps);

  final List<Object> _steps;

  final List<String> methods = <String>[];
  final List<String> urls = <String>[];
  int _index = 0;

  Future<http.StreamedResponse> _handle(
    http.BaseRequest request,
    http.ByteStream bodyStream,
  ) async {
    methods.add(request.method);
    urls.add(request.url.toString());
    if (_index >= _steps.length) {
      return _jsonResponse('unexpected request overflow', status: 500);
    }
    final Object step = _steps[_index++];
    if (step is List<String>) {
      return _sseStep(step);
    }
    return step as http.StreamedResponse;
  }

  http.Client get asClient => MockClient.streaming(_handle);
}

/// The persistent integration preset: OpenCode Serve engine plus a
/// conversation key — the exact config shape the agent controller builds
/// for a chat turn.
const LlmConfig _persistentConfig = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
  engine: LlmEngine.opencodeServe,
  conversationKey: 'chat-int',
);

const List<Map<String, dynamic>> _messages = <Map<String, dynamic>>[
  <String, dynamic>{'role': 'system', 'content': 'Be terse.'},
  <String, dynamic>{'role': 'user', 'content': 'hi'},
];

/// A session-scoped event payload — only OUR session's traffic matters.
Map<String, dynamic> _sessionEvent(String sessionId) => <String, dynamic>{
  'sessionID': sessionId,
};

Map<String, dynamic> _delta(String sessionId, String text) => <String, dynamic>{
  'sessionID': sessionId,
  'delta': text,
};

Map<String, dynamic> _userMessage(String id, String text) => <String, dynamic>{
  'id': id,
  'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
  'text': text,
  'type': 'user',
};

/// A COMPLETED assistant message — the shape the answer extraction reads.
Map<String, dynamic> _assistantMessage(String id, String text) =>
    <String, dynamic>{
      'id': id,
      'time': <String, dynamic>{
        'created': '2026-02-01T00:00:01.000Z',
        'completed': '2026-02-01T00:00:05.000Z',
      },
      'type': 'assistant',
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': text},
      ],
    };

void main() {
  group('providerPresets order (user-facing picker)', () {
    test('OpenCode Native leads, OpenCode Serve follows, then OpenRouter', () {
      // v1.68.0 — the EMBEDDED runtime tops the picker; the paired-server
      // preset sits right under it so the two OpenCode flavors stay
      // visually together.
      expect(providerPresets.keys.first, 'OpenCode Native');
      expect(providerPresets['OpenCode Native'], 'http://127.0.0.1:4097');
      expect(providerPresets.keys.elementAt(1), 'OpenCode Serve');
      expect(providerPresets['OpenCode Serve'], 'http://127.0.0.1:4096');
      expect(providerPresets.keys.elementAt(2), 'OpenRouter');
    });
  });

  group('llmEngineFromName', () {
    test('maps the persisted opencodeServe wire name', () {
      expect(llmEngineFromName('opencodeServe'), LlmEngine.opencodeServe);
    });

    test('maps the persisted opencodeNative wire name (v1.68.0)', () {
      expect(llmEngineFromName('opencodeNative'), LlmEngine.opencodeNative);
    });

    test('unknown and null names degrade to auto, never crash', () {
      expect(llmEngineFromName('bogus'), LlmEngine.auto);
      expect(llmEngineFromName(null), LlmEngine.auto);
    });
  });

  group('provider defaults', () {
    test('engine is pinned to opencodeServe, model stays live', () {
      expect(providerDefaultEngines['OpenCode Serve'], LlmEngine.opencodeServe);
      expect(providerDefaultModels['OpenCode Serve'], isNull);
    });

    test('OpenCode Native pins its own engine and live models (v1.68.0)', () {
      expect(
        providerDefaultEngines['OpenCode Native'],
        LlmEngine.opencodeNative,
      );
      expect(providerDefaultModels['OpenCode Native'], isNull);
    });

    test('AppSettings() seeds both OpenCode presets with pinned engines', () {
      final AppSettings settings = AppSettings();
      expect(settings.presets.first.name, 'OpenCode Native');
      expect(settings.presets.first.engine, LlmEngine.opencodeNative);
      expect(settings.presets.first.baseUrl, 'http://127.0.0.1:4097');
      final int serveIndex = settings.presets.indexWhere(
        (ProviderPreset p) => p.name == 'OpenCode Serve',
      );
      expect(serveIndex, 1);
      expect(settings.presets[serveIndex].engine, LlmEngine.opencodeServe);
      expect(settings.presets[serveIndex].baseUrl, 'http://127.0.0.1:4096');
    });
  });

  group('ModelCatalogClient — OpenCode Serve engine', () {
    test('GETs /api/model with Basic auth and parses the payload', () async {
      Uri? capturedUrl;
      Map<String, String>? capturedHeaders;
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          capturedUrl = request.url;
          capturedHeaders = Map<String, String>.from(request.headers);
          return _jsonResponse(<String, dynamic>{
            'location': <String, dynamic>{'id': 'loc_1'},
            'data': <Map<String, dynamic>>[_modelInfo()],
          });
        }),
      );

      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'http://127.0.0.1:4096/',
        apiKey: 'secret',
        engine: LlmEngine.opencodeServe,
      );

      // Trailing slash stripped; the session API path — never /models.
      expect(capturedUrl.toString(), 'http://127.0.0.1:4096/api/model');
      // Basic auth is 'Basic ' + base64('opencode:<password>').
      expect(capturedHeaders?['Authorization'], _basicAuthSecret);
      expect(capturedHeaders?['Accept'], 'application/json');

      // Id stored joined (providerID/id), limit.context and tools carried.
      expect(models, hasLength(1));
      expect(models.single.id, 'anthropic/claude-sonnet-4-5');
      expect(models.single.name, 'Claude Sonnet 4.5');
      expect(models.single.contextLength, 200000);
      expect(models.single.supportsTools, isTrue);
    });

    test('cold-location quirk: empty first answer retried once', () async {
      final List<String> urls = <String>[];
      int calls = 0;
      // Maps (NOT pre-encoded strings) — _jsonResponse does the encoding.
      final Map<String, dynamic> emptyBody = <String, dynamic>{
        'data': <dynamic>[],
      };
      final Map<String, dynamic> fullBody = <String, dynamic>{
        'data': <Map<String, dynamic>>[_modelInfo()],
      };
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          urls.add(request.url.toString());
          calls++;
          return _jsonResponse(calls == 1 ? emptyBody : fullBody);
        }),
      );

      // The retry path waits ~1s between attempts — real time in this
      // test, ~1s total.
      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'http://127.0.0.1:4096',
        apiKey: 'secret',
        engine: LlmEngine.opencodeServe,
      );

      expect(models, hasLength(1));
      expect(models.single.id, 'anthropic/claude-sonnet-4-5');
      // TWO GETs to /api/model — the empty first answer was retried once.
      expect(urls, hasLength(2));
      expect(urls, everyElement('http://127.0.0.1:4096/api/model'));
    });

    test('401 becomes the wrong-password exception', () async {
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          return _jsonResponse(
            '{"message":"Authentication required"}',
            status: 401,
          );
        }),
      );

      await expectLater(
        client.fetchModels(
          baseUrl: 'http://127.0.0.1:4096',
          apiKey: 'wrong-password',
          engine: LlmEngine.opencodeServe,
        ),
        throwsA(
          isA<ModelCatalogException>()
              .having(
                (ModelCatalogException e) => e.statusCode,
                'statusCode',
                401,
              )
              .having(
                (ModelCatalogException e) => e.message,
                'message',
                contains('wrong password'),
              ),
        ),
      );
    });
  });

  group('ModelCatalogClient — legacy engine regression guard', () {
    test('engine omitted still GETs /models with Bearer', () async {
      Uri? capturedUrl;
      Map<String, String>? capturedHeaders;
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          capturedUrl = request.url;
          capturedHeaders = Map<String, String>.from(request.headers);
          return _jsonResponse(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'zai/glm-5.3'},
            ],
          });
        }),
      );

      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'https://api.inferhub.dev/v1/',
        apiKey: 'sk-airo-test',
      );

      expect(capturedUrl.toString(), 'https://api.inferhub.dev/v1/models');
      expect(capturedHeaders?['Authorization'], 'Bearer sk-airo-test');
      expect(models.single.id, 'zai/glm-5.3');

      // The explicit auto spelling takes the exact same legacy path.
      final List<RemoteModel> again = await client.fetchModels(
        baseUrl: 'https://api.inferhub.dev/v1',
        apiKey: 'sk-airo-test',
        engine: LlmEngine.auto,
      );
      expect(again.single.id, 'zai/glm-5.3');
      expect(capturedUrl.toString(), 'https://api.inferhub.dev/v1/models');
    });
  });

  group('llmClientProvider wiring', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp(
        'zagents_opencode_wiring',
      );
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('opencodeServe picks OpenCodeServeClient, auto does not', () {
      final ProviderContainer opencode = ProviderContainer(
        overrides: testOverrides(
          dir: tempDir,
          settings: AppSettings(engine: LlmEngine.opencodeServe),
        ),
      );
      addTearDown(opencode.dispose);
      expect(opencode.read(llmClientProvider), isA<OpenCodeServeClient>());

      final ProviderContainer legacy = ProviderContainer(
        overrides: testOverrides(dir: tempDir, settings: AppSettings()),
      );
      addTearDown(legacy.dispose);
      expect(legacy.read(llmClientProvider), isA<AgentRouterLlmClient>());
    });
  });

  group('l10n — OpenCode Serve strings', () {
    test('engine label + field hints are present in all three bundles', () {
      for (final AppStrings s in <AppStrings>[
        appStringsFor('en'),
        appStringsFor('id'),
        appStringsFor('es'),
      ]) {
        expect(s.engineOpenCodeServe, 'OpenCode Serve');
        expect(s.opencodePasswordHint, isNotEmpty);
        expect(s.opencodeBaseUrlHint, isNotEmpty);
      }
      // Spot-check the wording the preset editor actually shows.
      expect(
        appStringsFor('en').opencodeBaseUrlHint,
        contains('127.0.0.1:4096'),
      );
      expect(
        appStringsFor('id').opencodePasswordHint,
        contains('OPENCODE_PASSWORD'),
      );
      expect(appStringsFor('es').opencodeBaseUrlHint, contains('4096'));
    });
  });

  group('v1.56.0 — persistent chat integration', () {
    test('LlmConfig.conversationKey defaults to null and round-trips', () {
      const LlmConfig bare = LlmConfig(
        baseUrl: 'http://127.0.0.1:4096',
        apiKey: 'secret',
        model: 'anthropic/claude-sonnet-4-5',
      );
      expect(bare.conversationKey, isNull);

      const LlmConfig keyed = LlmConfig(
        baseUrl: 'http://127.0.0.1:4096',
        apiKey: 'secret',
        model: 'anthropic/claude-sonnet-4-5',
        conversationKey: 'chat-1',
      );
      expect(keyed.conversationKey, 'chat-1');
    });

    test(
      'first turn: create → prompt → live deltas → read; session kept',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final _ScriptedServer server = _ScriptedServer(<Object>[
          // Session create — untitled; the server generates the title.
          _jsonResponse(<String, dynamic>{
            'data': <String, dynamic>{'id': 'ses_x1'},
          }),
          // Prompt envelope — the created user message's id.
          _jsonResponse(<String, dynamic>{
            'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
          }),
          // The live bus: run started → two text deltas → succeeded.
          <String>[
            _sseFrame('session.execution.started', _sessionEvent('ses_x1')),
            _sseFrame('session.text.delta', _delta('ses_x1', 'He')),
            _sseFrame('session.text.delta', _delta('ses_x1', 'llo')),
            _sseFrame('session.execution.succeeded', _sessionEvent('ses_x1')),
          ],
          // The single post-terminal message read (completed assistant).
          _jsonResponse(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              _userMessage('msg_u1', 'hi'),
              _assistantMessage('msg_a1', 'Hello'),
            ],
          }),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );
        final List<String> deltas = <String>[];

        final AssistantTurn turn = await client.complete(
          config: _persistentConfig,
          messages: _messages,
          onDelta: deltas.add,
        );

        expect(turn.content, 'Hello');
        // The live deltas streamed in order — never re-emitted at the end.
        expect(deltas, <String>['He', 'llo']);
        // The persistent session SURVIVES the turn: no DELETE request.
        expect(server.methods.contains('DELETE'), isFalse);
        // The registry binds the conversation key to the server session.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        expect((await registry.find('chat-int'))?.sessionId, 'ses_x1');
      },
    );

    test('second turn reuses the session (one create total)', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        // Turn 1 — the only POST /api/session of the conversation.
        _jsonResponse(<String, dynamic>{
          'data': <String, dynamic>{'id': 'ses_x1'},
        }),
        _jsonResponse(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u1', 'type': 'user'},
        }),
        <String>[
          _sseFrame('session.execution.started', _sessionEvent('ses_x1')),
          _sseFrame('session.text.delta', _delta('ses_x1', 'He')),
          _sseFrame('session.execution.succeeded', _sessionEvent('ses_x1')),
        ],
        _jsonResponse(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Hello'),
          ],
        }),
        // Turn 2 — the remembered session: NO create, prompt straight
        // away, then stream and read.
        _jsonResponse(<String, dynamic>{
          'data': <String, dynamic>{'id': 'msg_u2', 'type': 'user'},
        }),
        <String>[
          _sseFrame('session.execution.started', _sessionEvent('ses_x1')),
          _sseFrame('session.text.delta', _delta('ses_x1', 'Aga')),
          _sseFrame('session.text.delta', _delta('ses_x1', 'in!')),
          _sseFrame('session.execution.succeeded', _sessionEvent('ses_x1')),
        ],
        _jsonResponse(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            _userMessage('msg_u1', 'hi'),
            _assistantMessage('msg_a1', 'Hello'),
            _userMessage('msg_u2', 'hi again'),
            _assistantMessage('msg_a2', 'Hello again'),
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
      expect(first.content, 'Hello');
      final AssistantTurn second = await client.complete(
        config: _persistentConfig,
        messages: <Map<String, dynamic>>[
          <String, dynamic>{'role': 'user', 'content': 'hi again'},
        ],
      );
      expect(second.content, 'Hello again');

      // Exactly ONE POST /api/session across BOTH turns, never a wait,
      // never a delete — the server owns the context between turns.
      expect(
        server.urls.where(
          (String u) => u == 'http://127.0.0.1:4096/api/session',
        ),
        hasLength(1),
      );
      expect(server.urls.where((String u) => u.endsWith('/wait')), isEmpty);
      expect(server.methods.contains('DELETE'), isFalse);
    });

    test(
      'forgetOpenCodeSession: failing DELETE never throws, still forgets',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          OpenCodeSessionRegistry.kPrefsKey:
              '{"chat-del":{"sessionId":"ses_x"}}',
        });
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _jsonResponse(<String, dynamic>{'message': 'boom'}, status: 500),
        ]);

        await expectLater(
          forgetOpenCodeSession(
            'chat-del',
            baseUrl: 'http://127.0.0.1:4096',
            password: 'secret',
            client: server.asClient,
          ),
          completes,
        );

        // The DELETE was still attempted against the remembered session…
        expect(server.methods, <String>['DELETE']);
        expect(server.urls.single, 'http://127.0.0.1:4096/api/session/ses_x');
        // …and the local binding is gone regardless of the 500.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        expect(await registry.find('chat-del'), isNull);
      },
    );
  });
}
