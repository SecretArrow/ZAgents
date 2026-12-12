/// Unit tests for the multilingual VOICE execution bridge (v1.58.0).
library;

///
/// A scripted OpenCode Serve answers every request in order while the
/// harness records method, URL, headers and body of each call — the
/// same self-contained pattern the task-runner tests use, duplicated
/// here on purpose so this file stays independently runnable.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/models/models.dart' show LlmEngine;
import 'package:zagents/services/llm_client.dart';
import 'package:zagents/services/opencode_client.dart';
import 'package:zagents/services/opencode_session_registry.dart';
import 'package:zagents/services/opencode_task_repository.dart';
import 'package:zagents/services/opencode_task_runner.dart';
import 'package:zagents/services/voice_opencode_bridge.dart';

/// The preset under test: the OpenCode Serve transport pinned to its
/// engine, a password and a parseable provider/model pair.
const LlmConfig _config = LlmConfig(
  baseUrl: 'http://127.0.0.1:4096/',
  apiKey: 'secret',
  model: 'anthropic/claude-sonnet-4-5',
  engine: LlmEngine.opencodeServe,
);

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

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

/// A fake OpenCode Serve answering a FIXED sequence of steps while
/// recording every request (method, URL, headers, body). Overflow
/// requests are answered 500 so the request-count and sequence
/// assertions stay the primary failure signal.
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

/// One scripted turn against [session]: prompt envelope for [userId],
/// a live SSE stretch (connected, [toolFrames], one [delta],
/// succeeded) and the final message read answering [assistantText].
List<Object> _turnSteps(
  String userId,
  String assistantText, {
  String session = 'ses_1',
  String delta = 'chunk',
  List<Map<String, dynamic>> toolFrames = const <Map<String, dynamic>>[],
}) => <Object>[
  _json(_promptEnvelope(userId)),
  _SseStep(<String>[
    _sseFrame(_connected()),
    for (final Map<String, dynamic> frame in toolFrames) _sseFrame(frame),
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
http.Response _create(String id) => _json(<String, dynamic>{
  'data': <String, dynamic>{'id': id},
});

/// Decodes the `text` field of the request body recorded at [index].
String _promptTextOf(_ScriptedServer server, int index) =>
    (jsonDecode(server.bodies[index]) as Map<String, dynamic>)['text']
        as String;

/// How often [needle] occurs in [haystack] — the header-duplication
/// assertions count on it.
int _countOf(String haystack, String needle) =>
    haystack.split(needle).length - 1;

/// A runner over a fresh repository, zero backoff and a fixed clock.
OpenCodeTaskRunner _runner(OpenCodeTaskRepository repository) =>
    OpenCodeTaskRunner(
      client: OpenCodeServeClient(),
      repository: repository,
      backoff: (_) => Duration.zero,
      clock: () => DateTime(2026, 2, 1),
    );

void main() {
  group('runVoiceOpenCodeTask', () {
    test('happy path: completed run, spoken reply and artifacts', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'Sudah selesai.\nZAGENTS-COMPLETE: selesai dibuat\n'
              'ZAGENTS-ARTIFACTS: /tmp/x.py',
          delta: 'selesai',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();

      final VoiceOpenCodeRun run = await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        callClient: server.asClient,
      );

      expect(run.status, 'completed');
      expect(run.userLanguage, 'id');
      expect(run.summary, 'selesai dibuat');
      expect(run.rawReply, isNotNull);
      expect(run.rawReply, contains('ZAGENTS-COMPLETE: selesai dibuat'));
      expect(run.artifacts, <String>['/tmp/x.py']);
      expect(run.approval, isNull);
      // The transient run still bound its session under a 'voice-'
      // registry key — turn continuity without a repository row.
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final Map<String, dynamic> registered = jsonDecode(
        prefs.getString(OpenCodeSessionRegistry.kPrefsKey) ?? '{}',
      ) as Map<String, dynamic>;
      expect(registered.keys.single, startsWith('voice-'));
    });

    test(
      'turn-1 prompt: language block and protocol, header not doubled',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final _ScriptedServer server = _ScriptedServer(<Object>[
          _create('ses_1'),
          ..._turnSteps(
            'msg_u1',
            'ZAGENTS-COMPLETE: selesai dibuat',
            delta: 'selesai',
          ),
        ]);
        final OpenCodeTaskRepository repository =
            await OpenCodeTaskRepository.create();

        await runVoiceOpenCodeTask(
          runner: _runner(repository),
          config: _config,
          userLanguage: 'id',
          objective: 'buat aplikasi kecil',
          callClient: server.asClient,
        );

        final String prompt = _promptTextOf(server, 1);
        expect(prompt, contains('VOICE EXECUTION LANGUAGE RULES'));
        expect(prompt, contains('Indonesian'));
        expect(prompt, contains('ZAGENTS-COMPLETE:'));
        expect(prompt, contains('buat aplikasi kecil'));
        // The runner prepends the v1.57 protocol header itself — the
        // bridge must not embed a second copy inside the objective.
        expect(_countOf(prompt, 'ZAGENTS EXECUTION PROTOCOL'), 1);
        // Header first, then the language rules, then the objective.
        expect(
          prompt.indexOf('ZAGENTS EXECUTION PROTOCOL'),
          lessThan(prompt.indexOf('VOICE EXECUTION LANGUAGE RULES')),
        );
        expect(
          prompt.indexOf('VOICE EXECUTION LANGUAGE RULES'),
          lessThan(prompt.indexOf('buat aplikasi kecil')),
        );
      },
    );

    test('approval marker pauses the run with the approval row', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'Perlu persetujuan.\n'
              'ZAGENTS-APPROVAL: deploy to prod | prod traffic',
          delta: 'persetujuan',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();

      final VoiceOpenCodeRun paused = await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        callClient: server.asClient,
      );

      expect(paused.status, 'awaitingApproval');
      expect(paused.approval, isNotNull);
      expect(paused.approval!['action'], 'deploy to prod');
      expect(paused.approval!['consequences'], 'prod traffic');
      expect(paused.approval!['sessionId'], 'ses_1');
      expect(paused.approval!['conversationKey'], startsWith('voice-'));
      expect(paused.rawReply, contains('ZAGENTS-APPROVAL'));
      // Paused runs leave no repository row either.
      expect(await repository.list(), isEmpty);
    });

    test('approved decision resumes the paused session', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer first = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-APPROVAL: deploy to prod | prod traffic',
          delta: 'persetujuan',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final OpenCodeTaskRunner runner = _runner(repository);

      final VoiceOpenCodeRun paused = await runVoiceOpenCodeTask(
        runner: runner,
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        callClient: first.asClient,
      );
      expect(paused.status, 'awaitingApproval');

      final _ScriptedServer second = _ScriptedServer(<Object>[
        ..._turnSteps(
          'msg_u2',
          'ZAGENTS-COMPLETE: deployed',
          delta: 'deployed',
        ),
      ]);
      final VoiceOpenCodeRun done = await runVoiceOpenCodeTask(
        runner: runner,
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        approvalDecision: OpenCodeApprovalDecision.approved,
        pendingApproval: paused.approval,
        callClient: second.asClient,
      );

      expect(done.status, 'completed');
      expect(done.summary, 'deployed');
      expect(done.approval, isNull);
      final String decisionPrompt = _promptTextOf(second, 0);
      expect(decisionPrompt, contains('APPROVED'));
      expect(decisionPrompt, contains('deploy to prod'));
      // The resume re-prompts the paused session: prompt, stream, read
      // only — no fresh create.
      expect(second.methods, <String>['POST', 'GET', 'GET']);
    });

    test('reply deltas stream through to the caller', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: selesai dibuat',
          delta: 'selesai',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final List<String> deltas = <String>[];

      await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        onDelta: deltas.add,
        callClient: server.asClient,
      );

      expect(deltas, <String>['selesai']);
    });

    test('tool activity reaches onProgress as journal lines', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: selesai dibuat',
          toolFrames: <Map<String, dynamic>>[
            _toolInputStarted('ses_1', 'tool_1', 'bash'),
            _toolSuccess('ses_1', 'tool_1', _textContent('done - ok')),
          ],
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();
      final List<String> lines = <String>[];

      await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        onProgress: lines.add,
        callClient: server.asClient,
      );

      expect(lines, contains('bash: started'));
      expect(lines, contains('bash: success — done - ok'));
    });

    test('blocked marker ends the run blocked', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'Tidak bisa.\nZAGENTS-BLOCKED: tidak bisa lanjut',
          delta: 'tidak bisa',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();

      final VoiceOpenCodeRun run = await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        callClient: server.asClient,
      );

      expect(run.status, 'blocked');
      expect(run.summary, 'tidak bisa lanjut');
      expect(run.rawReply, contains('ZAGENTS-BLOCKED'));
      expect(run.artifacts, isEmpty);
    });

    test('transient run leaves the task repository empty', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        ..._turnSteps(
          'msg_u1',
          'ZAGENTS-COMPLETE: selesai dibuat',
          delta: 'selesai',
        ),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();

      await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        callClient: server.asClient,
      );

      expect(await repository.list(), isEmpty);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(OpenCodeTaskRepository.kPrefsKey), isNull);
    });

    test('abort at start answers aborted without a reply', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _ScriptedServer server = _ScriptedServer(<Object>[
        _create('ses_1'),
        http.Response('', 204),
      ]);
      final OpenCodeTaskRepository repository =
          await OpenCodeTaskRepository.create();

      final VoiceOpenCodeRun run = await runVoiceOpenCodeTask(
        runner: _runner(repository),
        config: _config,
        userLanguage: 'id',
        objective: 'buat aplikasi kecil',
        shouldAbort: () => true,
        callClient: server.asClient,
      );

      expect(run.status, 'aborted');
      expect(run.summary, 'stopped by user');
      expect(run.rawReply, isNull);
      expect(run.approval, isNull);
    });
  });
}
