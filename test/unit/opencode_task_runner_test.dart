/// Unit tests for the OpenCode Serve EXECUTION task runner (v1.57.0).
///
/// A scripted OpenCode Serve answers every request in order while the
/// harness records method, URL, headers and body of each call — the
/// same self-contained pattern the client turn tests use, duplicated
/// here on purpose so this file stays independently runnable.
import 'dart:convert';
import 'dart:io' show SocketException;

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

/// Basic auth value every request must carry: base64('opencode:secret').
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

/// A scripted SSE response: [frames] render as the whole event-bus
/// body for one GET.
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

/// A step that fails the request outright — a network-down simulation
/// surfacing as a retryable connection error.
class _ErrorStep {
  const _ErrorStep(this.error);

  final SocketException error;
}

/// A fake OpenCode Serve answering a FIXED sequence of steps while
/// recording every request (method, URL, headers, body). Overflow
/// requests are answered 500 so the request-count and sequence
/// assertions stay the primary failure signal.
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
    if (step is _ErrorStep) {
      throw step.error;
    }
    return _streamed(step as http.Response, request);
  }

  static http.StreamedResponse _streamed(
    http.Response response,
    http.BaseRequest request,
  ) =>
      http.StreamedResponse(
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

Map<String, dynamic> _succeeded(String sessionId) => _evt(
      'session.execution.succeeded',
      <String, dynamic>{'sessionID': sessionId},
    );

Map<String, dynamic> _toolInputStarted(
  String sessionId,
  String id,
  String name,
) => _evt(
      'session.tool.input.started',
      <String, dynamic>{
        'sessionID': sessionId,
        'assistantMessageID': 'msg_a1',
        'id': id,
        'name': name,
      },
    );

Map<String, dynamic> _toolSuccess(
  String sessionId,
  String id,
  List<Map<String, dynamic>> content,
) => _evt(
      'session.tool.success',
      <String, dynamic>{
        'sessionID': sessionId,
        'assistantMessageID': 'msg_a1',
        'id': id,
        'executed': true,
        'content': content,
      },
    );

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
        <String, dynamic>{'type': 'reasoning', 'text': 'thinking'},
        <String, dynamic>{'type': 'text', 'text': text},
      ],
      'finish': <String, dynamic>{'reason': 'stop'},
    };

/// The queued inbox item the prompt endpoint answers.
Map<String, dynamic> _promptEnvelope(String id) => <String, dynamic>{
      'data': <String, dynamic>{
        'id': id,
        'type': 'user',
        'time': <String, dynamic>{'created': '2026-02-01T00:00:00.000Z'},
      },
    };

/// A fresh task record — explicit time constants only; the runner's
/// injectable clock stamps everything during the run.
OpenCodeTaskRecord _task({
  String id = 't1',
  String objective = 'build the app',
  int maxSteps = 8,
}) =>
    OpenCodeTaskRecord(
      id: id,
      objective: objective,
      conversationKey: 'task-$id',
      maxSteps: maxSteps,
      createdAt: DateTime(2026, 2, 1, 9),
    );

/// One scripted turn against [session]: prompt envelope for [userId],
/// a live SSE stretch (connected, [toolFrames], one [delta],
/// succeeded) and the final message read answering [assistantText].
List<Object> _turnSteps(
  String userId,
  String assistantText, {
  String session = 'ses_1',
  String delta = 'chunk',
  List<Map<String, dynamic>> toolFrames = const <Map<String, dynamic>>[],
}) =>
    <Object>[
      _promptEnvelope(userId),
      _SseStep(<String>[
        _sseFrame(_connected()),
        for (final Map<String, dynamic> frame in toolFrames)
          _sseFrame(frame),
        _sseFrame(_delta(session, delta)),
        _sseFrame(_succeeded(session)),
      ]),
      _json(<String, dynamic>{
        'data': <Map<String, dynamic>>[
          _userMessage(userId, 'prompt'),
          _assistantMessage('msg_a1', assistantText),
        ],
      }),
    ];

/// The session-create step answering [id].
http.Response _create(String id) => _json(
      <String, dynamic>{'data': <String, dynamic>{'id': id}},
    );

/// Decodes the `text` field of the request body recorded at [index].
String _promptTextOf(_ScriptedServer server, int index) =>
    (jsonDecode(server.bodies[index]) as Map<String, dynamic>)['text']
        as String;

void main() {
  group('OpenCodeTaskRunner', () {
    test('completes in two turns, journaling both prompts', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      const String finalReply =
          'ZAGENTS-COMPLETE: built the app\n'
          'ZAGENTS-ARTIFACTS: /tmp/a.py, /tmp/b.py';
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps('msg_u1', 'Working on it', delta: 'Working'),
        ..._turnSteps('msg_u2', finalReply, delta: 'built'),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.completed);
      expect(result.summary, 'built the app');
      expect(result.turns, 2);
      expect(result.artifacts, <String>['/tmp/a.py', '/tmp/b.py']);

      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      expect(reloaded!.status, OpenCodeTaskStatus.completed);
      expect(reloaded.completedSteps, 2);
      expect(reloaded.sessionId, 'ses_1');
      expect(reloaded.startedAt, DateTime(2026, 2, 1));
      expect(reloaded.finishedAt, DateTime(2026, 2, 1));

      // create, prompt, stream, read — twice; never a DELETE.
      expect(server.methods, <String>[
        'POST', 'POST', 'GET', 'GET', 'POST', 'GET', 'GET',
      ]);
      expect(server.methods.contains('DELETE'), isFalse);
      for (final Map<String, String> headers in server.headerSets) {
        expect(headers['authorization'], _basicAuth);
      }
      final String firstPrompt = _promptTextOf(server, 1);
      expect(firstPrompt, contains('ZAGENTS EXECUTION PROTOCOL'));
      expect(firstPrompt, contains('build the app'));
      expect(
        _promptTextOf(server, 4),
        contains('Continue working toward the objective'),
      );
    });

    test('approval marker parks the run; approved decision resumes it',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer first = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'Ready to act.\n'
              'ZAGENTS-APPROVAL: deploy to prod | production traffic affected',
          delta: 'needs approval',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult paused = await runner.run(
        task: _task(),
        config: _config,
        callClient: first.asClient,
      );

      expect(paused.status, OpenCodeTaskStatus.awaitingApproval);
      expect(paused.turns, 1);
      expect(paused.summary, contains('deploy to prod'));
      final OpenCodeTaskRecord? parked = await repository.find('t1');
      expect(parked!.status, OpenCodeTaskStatus.awaitingApproval);
      expect(parked.approval!.action, 'deploy to prod');
      expect(parked.approval!.consequences, 'production traffic affected');
      expect(parked.finishedAt, isNull); // Paused, not ended.

      final _ScriptedServer second = _ScriptedServer(<Object>[
        ..._turnSteps(
          'msg_u2',
          'ZAGENTS-COMPLETE: deployed',
          delta: 'deployed',
        ),
      ]);
      final OpenCodeTaskResult done = await runner.run(
        task: parked,
        config: _config,
        approvalDecision: OpenCodeApprovalDecision.approved,
        callClient: second.asClient,
      );

      expect(done.status, OpenCodeTaskStatus.completed);
      expect(done.summary, 'deployed');
      expect(done.turns, 2);
      final String decisionPrompt = _promptTextOf(second, 0);
      expect(decisionPrompt, contains('APPROVED'));
      expect(decisionPrompt, contains('deploy to prod'));
      // Resume reuses the parked session: prompt, stream, read only.
      expect(second.methods, <String>['POST', 'GET', 'GET']);
    });

    test('denied decision: DENIED prompt, blocked marker ends the run',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer first = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-APPROVAL: deploy to prod | production traffic affected',
          delta: 'needs approval',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult paused = await runner.run(
        task: _task(),
        config: _config,
        callClient: first.asClient,
      );

      expect(paused.status, OpenCodeTaskStatus.awaitingApproval);

      final _ScriptedServer second = _ScriptedServer(<Object>[
        ..._turnSteps(
          'msg_u2',
          'ZAGENTS-BLOCKED: no alternative',
          delta: 'stopped',
        ),
      ]);
      final OpenCodeTaskResult denied = await runner.run(
        task: (await repository.find('t1'))!,
        config: _config,
        approvalDecision: OpenCodeApprovalDecision.denied,
        callClient: second.asClient,
      );

      expect(denied.status, OpenCodeTaskStatus.blocked);
      expect(denied.summary, 'no alternative');
      final String decisionPrompt = _promptTextOf(second, 0);
      expect(decisionPrompt, contains('DENIED'));
      expect(decisionPrompt, contains('deploy to prod'));
    });

    test('abort at loop start interrupts the session and parks aborted',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        http.Response('', 204),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        shouldAbort: () => true,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.aborted);
      expect(result.summary, 'stopped by user');
      expect(result.turns, 0);
      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      expect(reloaded!.status, OpenCodeTaskStatus.aborted);
      expect(reloaded.finishedAt, DateTime(2026, 2, 1));
      // The interrupt fired with auth, right after the session create.
      expect(server.methods, <String>['POST', 'POST']);
      expect(
        server.urls[1],
        'http://127.0.0.1:4096/api/session/ses_1/interrupt',
      );
      expect(server.headerSets[1]['authorization'], _basicAuth);
    });

    test('connection error retries after the injected zero backoff',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        const _ErrorStep(SocketException('connection refused')),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: recovered',
          delta: 'recovered',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.completed);
      expect(result.summary, 'recovered');
      expect(result.turns, 1);
      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      expect(reloaded!.status, OpenCodeTaskStatus.completed);
      expect(
        reloaded.logs
            .map((OpenCodeTaskLogEntry l) => l.message)
            .contains('connection error — retrying (attempt 1)'),
        isTrue,
      );
      // create, failed prompt, retried prompt, stream, read.
      expect(server.methods, <String>[
        'POST', 'POST', 'POST', 'GET', 'GET',
      ]);
    });

    test('404 heals: binding forgotten, fresh session re-bound', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey:
            '{"task-t6":{"sessionId":"ses_old",'
            '"providerId":"anthropic","modelId":"claude-sonnet-4-5"}}',
      });
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _json(<String, dynamic>{'message': 'session not found'}, status: 404),
        _create('ses_new'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: healed',
          session: 'ses_new',
          delta: 'healed',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(id: 't6'),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.completed);
      expect(result.summary, 'healed');
      expect(result.turns, 1);
      final OpenCodeTaskRecord? reloaded = await repository.find('t6');
      expect(reloaded!.sessionId, 'ses_new');
      expect(reloaded.status, OpenCodeTaskStatus.completed);
      expect(
        reloaded.logs
            .map((OpenCodeTaskLogEntry l) => l.message)
            .contains('session lost — re-created'),
        isTrue,
      );
      // The registry row is re-bound to the NEW session id.
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();
      final OpenCodeSessionEntry? entry = await registry.find('task-t6');
      expect(entry?.sessionId, 'ses_new');
      // dead prompt, fresh create, retried prompt, stream, read.
      expect(server.methods, <String>[
        'POST', 'POST', 'POST', 'GET', 'GET',
      ]);
      expect(
        server.urls[0],
        'http://127.0.0.1:4096/api/session/ses_old/prompt',
      );
    });

    test('no markers: the step budget blocks the run', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps('msg_u1', 'Thinking 1', delta: 'one'),
        ..._turnSteps('msg_u2', 'Thinking 2', delta: 'two'),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(maxSteps: 2),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.blocked);
      expect(result.summary, contains('step budget'));
      expect(result.turns, 2);
      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      expect(reloaded!.status, OpenCodeTaskStatus.blocked);
      expect(reloaded.completedSteps, 2);
    });

    test('transient run: repository untouched, progress still fired',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: transient done',
          delta: 'transient done',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );
      final List<OpenCodeTaskRecord> progress = <OpenCodeTaskRecord>[];
      final List<String> deltas = <String>[];

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        persist: false,
        onProgress: progress.add,
        onDelta: deltas.add,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.completed);
      expect(result.summary, 'transient done');
      // Live view: four commits (running, session, turn, completed) and
      // the streamed answer text.
      expect(progress, hasLength(4));
      expect(progress.first.status, OpenCodeTaskStatus.running);
      expect(progress.last.status, OpenCodeTaskStatus.completed);
      expect(deltas, <String>['transient done']);
      // The repository never saw a row.
      expect(await repository.list(), isEmpty);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(OpenCodeTaskRepository.kPrefsKey), isNull);
    });

    test('tool activity lands in the journal as tool-level lines', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final List<Map<String, dynamic>> toolFrames = <Map<String, dynamic>>[
        _toolInputStarted('ses_1', 'tool_1', 'bash'),
        _toolSuccess('ses_1', 'tool_1', _textContent('done - ok')),
      ];
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: ran the tool',
          toolFrames: toolFrames,
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
        repository: repository,
        backoff: (_) => Duration.zero,
        clock: () => DateTime(2026, 2, 1),
      );

      final OpenCodeTaskResult result = await runner.run(
        task: _task(),
        config: _config,
        callClient: server.asClient,
      );

      expect(result.status, OpenCodeTaskStatus.completed);
      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      final List<OpenCodeTaskLogEntry> toolLines = reloaded!.logs
          .where(
            (OpenCodeTaskLogEntry l) =>
                l.level == OpenCodeTaskLogLevel.tool &&
                l.message.contains('bash'),
          )
          .toList();
      expect(toolLines, hasLength(2));
      expect(toolLines[0].message, 'bash: started');
      expect(toolLines[1].message, 'bash: success — done - ok');
    });

    test('permanent error fails the run with the error text', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        _json(<String, dynamic>{'message': 'nope'}, status: 401),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = OpenCodeTaskRunner(
        client: OpenCodeServeClient(),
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
      expect(result.error, contains('wrong password'));
      expect(result.summary, contains('wrong password'));
      final OpenCodeTaskRecord? reloaded = await repository.find('t1');
      expect(reloaded!.status, OpenCodeTaskStatus.failed);
      expect(reloaded.error, contains('wrong password'));
      // create + failed prompt, nothing retried.
      expect(server.methods, <String>['POST', 'POST']);
    });
  });
}
