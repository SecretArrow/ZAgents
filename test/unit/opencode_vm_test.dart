import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zagents/services/opencode_vm.dart';

/// Server base WITH a trailing slash — every test asserts it is
/// normalized away before the `/api/...` path is appended.
const String _base = 'http://127.0.0.1:4096/';

/// The Basic auth value every request must carry —
/// base64('opencode:secret').
const String _basicAuth = 'Basic b3BlbmNvZGU6c2VjcmV0';

/// A JSON scripted response.
http.Response _json(Object body, {int status = 200}) => http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );

/// A raw-bytes scripted response.
http.Response _bytes(List<int> body, {int status = 200}) =>
    http.Response.fromList(body, status);

/// Case-insensitive header lookup, as the request was actually sent.
String? _header(http.Request request, String name) {
  for (final MapEntry<String, String> e in request.headers.entries) {
    if (e.key.toLowerCase() == name) return e.value;
  }
  return null;
}

/// Scripted transport: pops [steps] in order, one per request, and
/// logs every request so the tests can assert method, URL, headers
/// and body of each call.
http.Client _scripted(List<http.Response> steps, List<http.Request> log) {
  final List<http.Response> queue = List<http.Response>.of(steps);
  return MockClient((http.Request request) async {
    log.add(request);
    if (queue.isEmpty) {
      throw StateError('no scripted response for ${request.url}');
    }
    return queue.removeAt(0);
  });
}

/// The client under test — [client] scripted, [sleeper] instant so
/// shell drain loops never really sleep.
OpenCodeVmClient _vm(http.Client client) => OpenCodeVmClient(
      client: client,
      sleeper: () async {},
    );

/// The status-code and message shape every failure test asserts.
Matcher _vmFailure(int code, String fragment) => isA<OpenCodeVmException>()
    .having((OpenCodeVmException e) => e.statusCode, 'status code', code)
    .having(
      (OpenCodeVmException e) => e.message,
      'message',
      contains(fragment),
    );

void main() {
  group('OpenCodeVmClient.probe', () {
    test('strips the trailing slash and authenticates', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'version': '2.5.1',
              'pid': 17,
              'urls': <String>['http://127.0.0.1:4096'],
            }),
          ],
          log,
        ),
      );
      final OpenCodeServerInfo info =
          await vm.probe(baseUrl: _base, password: 'secret');
      expect(info.version, '2.5.1');
      expect(log.single.url.toString(), 'http://127.0.0.1:4096/api/info');
      expect(_header(log.single, 'authorization'), _basicAuth);
    });

    test('tolerates the {"data": …} envelope', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'data': <String, dynamic>{'version': '2.5.2', 'pid': 18},
            }),
          ],
          log,
        ),
      );
      final OpenCodeServerInfo info =
          await vm.probe(baseUrl: _base, password: 'secret');
      expect(info.version, '2.5.2');
    });

    test('degrades a non-string version to null', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{'version': 2.5, 'pid': 19}),
          ],
          log,
        ),
      );
      final OpenCodeServerInfo info =
          await vm.probe(baseUrl: _base, password: 'secret');
      expect(info.version, isNull);
    });

    test('maps a 401 to OpenCodeVmException with the status code',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              '_tag': 'UnauthorizedError',
              'message': 'bad password',
            }, status: 401),
          ],
          log,
        ),
      );
      await expectLater(
        vm.probe(baseUrl: _base, password: 'wrong'),
        throwsA(_vmFailure(401, 'server info probe')),
      );
    });
  });

  group('OpenCodeVmClient.activeSessions', () {
    test('digest shape: the {"data": …} map keys are the ids', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'data': <String, dynamic>{
                'ses_a': <String, dynamic>{'type': 'running'},
                'ses_b': <String, dynamic>{'type': 'running'},
              },
            }),
          ],
          log,
        ),
      );
      final List<String> ids =
          await vm.activeSessions(baseUrl: _base, password: 'secret');
      expect(ids, <String>['ses_a', 'ses_b']);
      expect(
        log.single.url.toString(),
        'http://127.0.0.1:4096/api/session/active',
      );
      expect(_header(log.single, 'authorization'), _basicAuth);
    });

    test('list form: strings pass, maps give ids, junk is skipped',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<dynamic>[
              'ses_1',
              <String, dynamic>{'id': 'ses_2'},
              42,
              <String, dynamic>{'nope': true},
              <String, dynamic>{'id': 7},
            ]),
          ],
          log,
        ),
      );
      final List<String> ids =
          await vm.activeSessions(baseUrl: _base, password: 'secret');
      expect(ids, <String>['ses_1', 'ses_2']);
    });
  });

  group('OpenCodeVmClient.readFile', () {
    test('returns the exact bytes over a segment-encoded path',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _bytes(<int>[0x00, 0x01, 0xFE, 0xFF, 0x41, 0x42]),
          ],
          log,
        ),
      );
      final List<int> bytes = await vm.readFile(
        baseUrl: _base,
        password: 'secret',
        path: 'docs/my file.txt',
      );
      expect(bytes, <int>[0x00, 0x01, 0xFE, 0xFF, 0x41, 0x42]);
      expect(
        log.single.url.toString(),
        'http://127.0.0.1:4096/api/fs/read/docs/my%20file.txt',
      );
      expect(_header(log.single, 'authorization'), _basicAuth);
    });

    test('maps a 404 to OpenCodeVmException with the status code',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              '_tag': 'FileNotFoundError',
              'message': 'no such file',
            }, status: 404),
          ],
          log,
        ),
      );
      await expectLater(
        vm.readFile(baseUrl: _base, password: 'secret', path: 'no.txt'),
        throwsA(_vmFailure(404, 'file read')),
      );
    });
  });

  group('OpenCodeVmClient.writeFile', () {
    test('POSTs the exact bytes as octet-stream with the path query',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'location': <String, dynamic>{'directory': '/w'},
              'data': <String, dynamic>{'path': '/w/logs/2026报告.txt'},
            }),
          ],
          log,
        ),
      );
      await vm.writeFile(
        baseUrl: _base,
        password: 'secret',
        path: 'logs/2026报告.txt',
        bytes: <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0xFF, 0x00],
      );
      final http.Request request = log.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/experimental/fs/write');
      expect(request.url.queryParameters['path'], 'logs/2026报告.txt');
      expect(request.url.query, contains('%E6%8A%A5'));
      expect(_header(request, 'content-type'), 'application/octet-stream');
      expect(_header(request, 'authorization'), _basicAuth);
      expect(
        request.bodyBytes,
        <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0xFF, 0x00],
      );
    });

    test('maps a 500 to OpenCodeVmException with the status code',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              '_tag': 'UnknownError',
              'message': 'disk full',
            }, status: 500),
          ],
          log,
        ),
      );
      await expectLater(
        vm.writeFile(
          baseUrl: _base,
          password: 'secret',
          path: 'x.bin',
          bytes: <int>[1, 2, 3],
        ),
        throwsA(_vmFailure(500, 'file write')),
      );
    });
  });

  group('OpenCodeVmClient.sessionDiffFiles', () {
    test('collects the path (or name) of each per-file object',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'data': <dynamic>[
                <String, dynamic>{'path': 'src/a.dart', 'name': 'a'},
                <String, dynamic>{'name': 'src/b.rs'},
                <String, dynamic>{'path': 'c.txt'},
                'not-a-map',
                42,
              ],
            }),
          ],
          log,
        ),
      );
      final List<String> files = await vm.sessionDiffFiles(
        baseUrl: _base,
        password: 'secret',
        sessionId: 'ses_9',
      );
      expect(files, <String>['src/a.dart', 'src/b.rs', 'c.txt']);
      expect(
        log.single.url.toString(),
        'http://127.0.0.1:4096/api/session/ses_9/diff',
      );
      expect(_header(log.single, 'authorization'), _basicAuth);
    });

    test('unknown shapes degrade to an empty list, never throwing',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[_json(<String, dynamic>{'data': 'weird'})],
          log,
        ),
      );
      final List<String> files = await vm.sessionDiffFiles(
        baseUrl: _base,
        password: 'secret',
        sessionId: 'ses_9',
      );
      expect(files, isEmpty);
    });
  });

  group('OpenCodeVmClient.runShell', () {
    test('posts the shell JSON and drains output across reads',
        () async {
      final List<http.Request> log = <http.Request>[];
      int sleeps = 0;
      final OpenCodeVmClient vm = OpenCodeVmClient(
        client: _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'location': <String, dynamic>{'directory': '/w'},
              'data': <String, dynamic>{
                'id': 'shl_1',
                'status': 'running',
                'command': 'echo hi',
                'cwd': '/tmp',
                'pid': 7,
                'time': <String, dynamic>{'started': 1},
              },
            }),
            _json(<String, dynamic>{
              'location': <String, dynamic>{'directory': '/w'},
              'data': <String, dynamic>{
                'output': 'hello ',
                'cursor': 6,
                'size': 12,
                'truncated': false,
              },
            }),
            _json(<String, dynamic>{
              'location': <String, dynamic>{'directory': '/w'},
              'data': <String, dynamic>{
                'output': 'world',
                'cursor': 12,
                'size': 12,
                'truncated': false,
              },
            }),
          ],
          log,
        ),
        sleeper: () async {
          sleeps++;
        },
      );
      final OpenCodeShellRun run = await vm.runShell(
        baseUrl: _base,
        password: 'secret',
        command: 'echo hi',
        cwd: '/tmp',
        timeoutMs: 1500,
      );
      expect(run.output, 'hello world');
      expect(run.exitCode, isNull);
      expect(sleeps, 1);
      final http.Request create = log[0];
      expect(create.method, 'POST');
      expect(create.url.toString(), 'http://127.0.0.1:4096/api/shell');
      expect(_header(create, 'authorization'), _basicAuth);
      expect(_header(create, 'content-type'), 'application/json');
      expect(
        jsonDecode(create.body),
        <String, dynamic>{
          'command': 'echo hi',
          'cwd': '/tmp',
          'timeout': 1500,
        },
      );
      expect(log[1].method, 'GET');
      expect(
        log[1].url.toString(),
        'http://127.0.0.1:4096/api/shell/shl_1/output?cursor=0',
      );
      expect(
        log[2].url.toString(),
        'http://127.0.0.1:4096/api/shell/shl_1/output?cursor=6',
      );
      expect(_header(log[1], 'authorization'), _basicAuth);
      expect(_header(log[2], 'authorization'), _basicAuth);
    });

    test('stops at a terminal status, keeping its exit code',
        () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'data': <String, dynamic>{'id': 'shl_9', 'status': 'running'},
            }),
            _json(<String, dynamic>{
              'data': <String, dynamic>{
                'output': 'denied',
                'cursor': 6,
                'size': 6,
                'truncated': false,
                'status': 'exited',
                'exit': 3,
              },
            }),
          ],
          log,
        ),
      );
      final OpenCodeShellRun run = await vm.runShell(
        baseUrl: _base,
        password: 'secret',
        command: 'false',
      );
      expect(run.output, 'denied');
      expect(run.exitCode, 3);
      expect(log, hasLength(2));
    });

    test('maps a failing output read to OpenCodeVmException', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              'data': <String, dynamic>{'id': 'shl_4', 'status': 'running'},
            }),
            _json(<String, dynamic>{
              '_tag': 'UnknownError',
              'message': 'boom',
            }, status: 500),
          ],
          log,
        ),
      );
      await expectLater(
        vm.runShell(baseUrl: _base, password: 'secret', command: 'x'),
        throwsA(_vmFailure(500, 'shell output read')),
      );
    });

    test('maps a failing shell start to OpenCodeVmException', () async {
      final List<http.Request> log = <http.Request>[];
      final OpenCodeVmClient vm = _vm(
        _scripted(
          <http.Response>[
            _json(<String, dynamic>{
              '_tag': 'InvalidRequestError',
              'message': 'no command',
            }, status: 400),
          ],
          log,
        ),
      );
      await expectLater(
        vm.runShell(baseUrl: _base, password: 'secret', command: ''),
        throwsA(_vmFailure(400, 'shell start')),
      );
    });
  });
}
