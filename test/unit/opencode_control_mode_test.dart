/// Unit tests for the OpenCode Serve CONTROL mode (v1.65.0).
library;

///
/// Three layers are pinned here:
/// 1. the pure seam — [tryParseOpenCodeControlMode] and
///    [openCodeSessionControlBody] (the wire contract, byte-for-byte);
/// 2. the transport seam — the mode decides the session-create body,
///    and a remembered binding created under the OTHER mode is dropped
///    and re-created instead of reused (legacy rows read as fullControl);
/// 3. the runner guard — an aiOnly transport fails a delegated task
///    BEFORE any request reaches the server, with the actionable
///    message, and the record persists as failed.
///
/// The scripted-server harness is the same self-contained pattern the
/// client turn tests use, duplicated on purpose so this file stays
/// independently runnable.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';
import 'package:zagents/services/opencode_session_registry.dart';
import 'package:zagents/services/opencode_task_model.dart';
import 'package:zagents/services/opencode_task_repository.dart';
import 'package:zagents/services/opencode_task_runner.dart';

/// The preset under test: trailing slash stripped, a password and a
/// parseable provider/model pair.
const LlmConfig _config = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
);

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

/// A scripted OpenCode Serve answering a FIXED sequence of steps while
/// recording every request (method, URL, body). Overflow requests are
/// answered 500 so the request-count assertions stay the primary
/// failure signal.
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
      return _streamed(
        http.Response('unexpected request overflow', 500),
        request,
      );
    }
    final Object step = _steps[_index++];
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

/// The session-create step answering [id].
http.Response _create(String id) => _json(<String, dynamic>{
  'data': <String, dynamic>{'id': id},
});

/// Decodes the JSON request body recorded at [index].
Map<String, dynamic> _bodyOf(_ScriptedServer server, int index) =>
    jsonDecode(server.bodies[index]) as Map<String, dynamic>;

/// The v1.65.0 deny-all ruleset, both wire shapes — what an aiOnly
/// session-create body must carry exactly.
const Map<String, Object> _aiOnlyBodyFields = <String, Object>{
  'permissions': <Map<String, String>>[
    <String, String>{'action': '*', 'resource': '*', 'effect': 'deny'},
  ],
  'permission': <Map<String, String>>[
    <String, String>{'permission': '*', 'pattern': '*', 'action': 'deny'},
  ],
};

/// The v1.65.0 fullControl ruleset, both wire shapes — allow-all plus
/// the one explicit v2 allow for `artifact_publish`.
const Map<String, Object> _fullControlBodyFields = <String, Object>{
  'permissions': <Map<String, String>>[
    <String, String>{'action': '*', 'resource': '*', 'effect': 'allow'},
    <String, String>{
      'action': 'artifact_publish',
      'resource': '*',
      'effect': 'allow',
    },
  ],
  'permission': <Map<String, String>>[
    <String, String>{'permission': '*', 'pattern': '*', 'action': 'allow'},
  ],
};

OpenCodeTaskRecord _task() => OpenCodeTaskRecord(
  id: 't1',
  objective: 'do the thing',
  conversationKey: 'task-1',
  createdAt: DateTime(2026, 2, 1, 9),
);

void main() {
  group('tryParseOpenCodeControlMode', () {
    test('parses both enum names exactly', () {
      expect(
        tryParseOpenCodeControlMode('fullControl'),
        OpenCodeControlMode.fullControl,
      );
      expect(tryParseOpenCodeControlMode('aiOnly'), OpenCodeControlMode.aiOnly);
    });

    test('tolerant: blank, null and unknown names degrade to null', () {
      expect(tryParseOpenCodeControlMode(null), isNull);
      expect(tryParseOpenCodeControlMode(''), isNull);
      expect(tryParseOpenCodeControlMode('  '), isNull);
      expect(tryParseOpenCodeControlMode('full'), isNull);
      expect(tryParseOpenCodeControlMode('bogus'), isNull);
      // Case-sensitive on purpose — the wire value is the enum's name.
      expect(tryParseOpenCodeControlMode('aionly'), isNull);
      expect(tryParseOpenCodeControlMode('FullControl'), isNull);
    });
  });

  group('openCodeSessionControlBody', () {
    test('fullControl: allow-all in both shapes + explicit publish allow', () {
      expect(
        openCodeSessionControlBody(OpenCodeControlMode.fullControl),
        _fullControlBodyFields,
      );
    });

    test('aiOnly: deny-all in both shapes', () {
      expect(
        openCodeSessionControlBody(OpenCodeControlMode.aiOnly),
        _aiOnlyBodyFields,
      );
    });
  });

  group('OpenCodeServeClient control mode', () {
    test(
      'no reader: fullControl default, body carries the allow-all rules',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _create('ses_1'),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );

        expect(client.resolveControlMode(), OpenCodeControlMode.fullControl);

        final String id = await client.ensureSession(
          config: _config,
          conversationKey: 'chat-1',
        );
        expect(id, 'ses_1');
        final Map<String, dynamic> body = _bodyOf(server, 0);
        expect(body['permissions'], _fullControlBodyFields['permissions']);
        expect(body['permission'], _fullControlBodyFields['permission']);
      },
    );

    test(
      'aiOnly reader: deny-all ruleset on the create, mode saved in the row',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _create('ses_2'),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
          modeReader: () => OpenCodeControlMode.aiOnly,
        );

        final String id = await client.ensureSession(
          config: _config,
          conversationKey: 'chat-1',
        );
        expect(id, 'ses_2');
        expect(server.urls.single, 'http://127.0.0.1:4096/api/session');
        final Map<String, dynamic> body = _bodyOf(server, 0);
        expect(body['permissions'], _aiOnlyBodyFields['permissions']);
        expect(body['permission'], _aiOnlyBodyFields['permission']);

        // The binding remembers the mode it was created under.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        final OpenCodeSessionEntry? entry = await registry.find('chat-1');
        expect(entry?.sessionId, 'ses_2');
        expect(entry?.controlMode, 'aiOnly');
      },
    );

    test(
      'legacy row (no controlMode) reads as fullControl: NO recreate',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          OpenCodeSessionRegistry.kPrefsKey:
              '{"chat-1":{"sessionId":"ses_9",'
              '"providerId":"anthropic","modelId":"claude-sonnet-4-5"}}',
        });
        final _ScriptedServer server = _ScriptedServer(<Object>[]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
        );

        final String id = await client.ensureSession(
          config: _config,
          conversationKey: 'chat-1',
        );
        expect(id, 'ses_9');
        expect(server.methods, isEmpty);
      },
    );

    test(
      'mode flip: the binding is dropped and a FRESH session is created',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          OpenCodeSessionRegistry.kPrefsKey:
              '{"chat-1":{"sessionId":"ses_old","controlMode":"aiOnly"}}',
        });
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _create('ses_new'),
        ]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
          // The setting flipped since ses_old was bound.
          modeReader: () => OpenCodeControlMode.fullControl,
        );

        final String id = await client.ensureSession(
          config: _config,
          conversationKey: 'chat-1',
        );
        expect(id, 'ses_new');
        expect(server.methods, <String>['POST']);
        final Map<String, dynamic> body = _bodyOf(server, 0);
        expect(body['permissions'], _fullControlBodyFields['permissions']);
        expect(body['permission'], _fullControlBodyFields['permission']);

        // The registry re-binds the key under the NEW session and mode.
        final OpenCodeSessionRegistry registry =
            await OpenCodeSessionRegistry.create();
        final OpenCodeSessionEntry? entry = await registry.find('chat-1');
        expect(entry?.sessionId, 'ses_new');
        expect(entry?.controlMode, 'fullControl');
      },
    );

    test(
      'same mode on the binding: remembered id returned untouched',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          OpenCodeSessionRegistry.kPrefsKey:
              '{"chat-1":{"sessionId":"ses_same","controlMode":"aiOnly"}}',
        });
        final _ScriptedServer server = _ScriptedServer(<Object>[]);
        final OpenCodeServeClient client = OpenCodeServeClient(
          client: server.asClient,
          modeReader: () => OpenCodeControlMode.aiOnly,
        );

        final String id = await client.ensureSession(
          config: _config,
          conversationKey: 'chat-1',
        );
        expect(id, 'ses_same');
        expect(server.methods, isEmpty);
      },
    );
  });

  group('OpenCodeTaskRunner control-mode guard', () {
    test('aiOnly fails the task BEFORE any request, with the actionable '
        'message, and persists the failed record', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      // ZERO scripted steps: any request would be an overflow (500), so
      // the empty methods list proves the guard fired first.
      final _ScriptedServer server = _ScriptedServer(<Object>[]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(
          client: server.asClient,
          modeReader: () => OpenCodeControlMode.aiOnly,
        ),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.failed);
      expect(result.turns, 0);
      expect(result.error, contains('AI-Only'));
      expect(result.error, contains('Full Control'));
      expect(server.methods, isEmpty);

      final OpenCodeTaskRecord? persisted = await repository.find('t1');
      expect(persisted!.status, OpenCodeTaskStatus.failed);
      expect(persisted.error, contains('AI-Only'));
      expect(persisted.finishedAt, DateTime(2026, 2, 1));
    });
  });
}
