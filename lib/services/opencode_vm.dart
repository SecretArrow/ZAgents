import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'opencode_client.dart';

/// Direct VM operations against a running `opencode serve` server —
/// v1.57.0.
///
/// [OpenCodeVmClient] speaks the slice of the OpenCode Serve v2 HTTP
/// API that acts on the SERVER'S OWN machine — the machine the
/// OpenCode process runs on: server identity, the sessions active in
/// that process, raw file reads and writes, the per-session diff file
/// list and shell command execution. That is the "virtual machine"
/// affordance of a paired server — the same box the agent itself runs
/// on — so nothing here routes through a session or the agent loop.
///
/// ## Endpoint fidelity
///
/// Every method implements exactly what the verified API digest
/// confirms — method, path, query, body and response shape:
/// `GET /api/info`, `GET /api/session/active`, `GET /api/fs/read/*`,
/// `POST /api/experimental/fs/write`, `GET /api/session/{id}/diff`,
/// `POST /api/shell` and `GET /api/shell/{id}/output`. Where the
/// digest leaves a shape open — which envelope wraps a schema, what
/// fields a per-file diff entry carries — parsing is tolerant and
/// NEVER fabricates success: an unrecognized shape degrades to a null
/// or empty result, and only transport failures and non-success HTTP
/// statuses raise [OpenCodeVmException].
///
/// ## Auth, base URL, transports
///
/// Every request carries HTTP Basic auth built by
/// [openCodeBasicAuthHeader] (username always [kOpenCodeUsername],
/// password the server's OPENCODE_PASSWORD) and a base URL normalized
/// by [normalizeOpenCodeBase] — trailing slashes stripped, the
/// `/api/...` paths spelled out here. Each request is bounded by
/// [requestTimeout]; calls without an injected client use a throwaway
/// [http.Client] closed in a `finally`, the same socket hygiene as
/// [OpenCodeServeClient].

/// Server identity from `GET /api/info`.
///
/// [version] is the server's `version` string, or null whenever the
/// response did not carry a STRING version — a non-string value
/// degrades to null, it is never stringified into a guess.
class OpenCodeServerInfo {
  const OpenCodeServerInfo({this.version});

  final String? version;
}

/// One [OpenCodeVmClient.runShell] result.
///
/// NOT guaranteed — and deliberately not pretended to be:
///
/// * The digest documents NO completion marker on the shell output
///   endpoint (`GET /api/shell/{id}/output` answers only `output`,
///   `cursor`, `size` and `truncated`), so [output] is everything the
///   server had captured when it was read. A command that is still
///   running may append more output afterwards; a completion is only
///   noticed when the server happens to echo a terminal shell
///   `status` ("exited", "timeout" or "killed") inside an output
///   envelope, which ends the collection.
/// * [exitCode] is the `exit` value the server exposed on the create
///   or output envelopes — null therefore means "unknown", never
///   "success".
/// * Collection is additionally bounded by the hard poll cap and the
///   per-request timeout in [OpenCodeVmClient].
class OpenCodeShellRun {
  const OpenCodeShellRun({required this.output, this.exitCode});

  final String output;

  final int? exitCode;
}

/// Failure of a VM operation: a transport error (network failure,
/// timeout) or a non-success HTTP status. Tolerant parsing NEVER
/// raises this — an unrecognized shape degrades to an empty or null
/// result instead.
class OpenCodeVmException implements Exception {
  const OpenCodeVmException(this.message, {this.statusCode});

  final String message;

  final int? statusCode;

  @override
  String toString() => 'OpenCodeVmException: $message';
}

/// The direct-VM client described by this file's library doc.
class OpenCodeVmClient {
  /// [client] is injected by tests; without it every request uses a
  /// throwaway [http.Client] that this client closes per call.
  /// [sleeper] replaces the real 500ms pause between shell-output
  /// polls — tests inject an instant one so drain loops finish
  /// without real delays.
  OpenCodeVmClient({http.Client? client, Future<void> Function()? sleeper})
      : _injected = client,
        _sleeper = sleeper ?? _defaultSleeper;

  final http.Client? _injected;

  final Future<void> Function() _sleeper;

  /// Per-request timeout for every VM call.
  static const Duration requestTimeout = Duration(seconds: 20);

  /// Hard cap on shell-output polls — bounds the drain loop even when
  /// a command keeps producing (or a server keeps echoing) output.
  static const int _maxShellPolls = 60;

  /// The real inter-poll pause; tests inject their own sleeper.
  static Future<void> _defaultSleeper() =>
      Future<void>.delayed(const Duration(milliseconds: 500));

  /// `GET /api/info` — server identity and readiness.
  ///
  /// Tolerates a bare `ServerInfo` object and the `{'data': …}`
  /// envelope; the version is taken only when it is a string — a
  /// non-string value degrades to a null [OpenCodeServerInfo.version],
  /// never a stringified guess.
  Future<OpenCodeServerInfo> probe({
    required String baseUrl,
    required String password,
  }) async {
    final http.Response response = await _get(
      Uri.parse('${normalizeOpenCodeBase(baseUrl)}/api/info'),
      password,
    );
    _expectStatus(response, 'server info probe');
    final Object? payload = _unwrapData(_decodeTolerant(response.body));
    String? version;
    if (payload is Map) {
      final Object? raw = payload['version'];
      if (raw is String) version = raw;
    }
    return OpenCodeServerInfo(version: version);
  }

  /// `GET /api/session/active` — the sessions running in the server
  /// process right now.
  ///
  /// The digest's confirmed shape is
  /// `{'data': {<sessionID>: {'type': 'running'}, …}}` — a map KEYED
  /// by session id — so a map payload yields its keys. A list payload
  /// is tolerated too (string entries, or maps carrying a string
  /// `id`); unrecognized entries are skipped, never guessed.
  Future<List<String>> activeSessions({
    required String baseUrl,
    required String password,
  }) async {
    final http.Response response = await _get(
      Uri.parse('${normalizeOpenCodeBase(baseUrl)}/api/session/active'),
      password,
    );
    _expectStatus(response, 'active session request');
    final Object? payload = _unwrapData(_decodeTolerant(response.body));
    if (payload is Map) {
      return payload.keys.whereType<String>().toList(growable: false);
    }
    if (payload is List) {
      return _activeIdsFromList(payload);
    }
    return const <String>[];
  }

  /// `GET /api/fs/read/<path>` — the raw bytes of one file, read from
  /// the server's default location.
  ///
  /// The digest documents the path as the raw wildcard tail after
  /// `/api/fs/read/`, so every `/`-separated segment is
  /// percent-encoded and re-joined. Returns the exact response bytes
  /// (`application/octet-stream`); anything but HTTP 200 (404 file or
  /// location missing, 503 …) raises [OpenCodeVmException] carrying
  /// the status code.
  Future<Uint8List> readFile({
    required String baseUrl,
    required String password,
    required String path,
  }) async {
    final http.Response response = await _get(
      Uri.parse(
        '${normalizeOpenCodeBase(baseUrl)}'
        '/api/fs/read/${_encodeFsTail(path)}',
      ),
      password,
    );
    _expectStatus(response, 'file read', only200: true);
    return response.bodyBytes;
  }

  /// `POST /api/experimental/fs/write?path=…` — writes [bytes] as the
  /// raw `application/octet-stream` body.
  ///
  /// The digest documents `path` as a required query parameter
  /// (absolute or relative; missing parent directories are created
  /// server-side; the write is NOT confined to the location). The
  /// echoed absolute path in the response is not needed and ignored;
  /// any non-2xx status raises [OpenCodeVmException].
  Future<void> writeFile({
    required String baseUrl,
    required String password,
    required String path,
    required List<int> bytes,
  }) async {
    final Uri uri = Uri.parse(
      '${normalizeOpenCodeBase(baseUrl)}'
      '/api/experimental/fs/write?path=${Uri.encodeQueryComponent(path)}',
    );
    final http.Response response = await _postBytes(uri, password, bytes);
    _expectStatus(response, 'file write');
  }

  /// `GET /api/session/<id>/diff` — the files one session turn
  /// touched.
  ///
  /// The digest describes the response only as "FileDiff.Info[]
  /// -style", without fixed entry fields, so each per-file object
  /// contributes its string `path` (or fallback `name`); an unknown
  /// shape degrades to an empty list and a parse can never throw —
  /// only the transport status can fail the call.
  Future<List<String>> sessionDiffFiles({
    required String baseUrl,
    required String password,
    required String sessionId,
  }) async {
    final http.Response response = await _get(
      Uri.parse(
        '${normalizeOpenCodeBase(baseUrl)}'
        '/api/session/${Uri.encodeComponent(sessionId)}/diff',
      ),
      password,
    );
    _expectStatus(response, 'session diff request');
    return _diffFileNames(_unwrapData(_decodeTolerant(response.body)));
  }

  /// `POST /api/shell` plus `GET /api/shell/<id>/output` — runs one
  /// non-interactive shell command on the server's machine and
  /// collects the output it captured.
  ///
  /// The create body follows the digest's schema exactly — `command`,
  /// optional `cwd`, optional `timeout` in milliseconds. The output
  /// then follows the digest's cursor protocol (the `cursor` query is
  /// the byte offset already read) and is appended until the capture
  /// is drained. The digest documents no completion marker on the
  /// output endpoint, so draining proves only that the bytes readable
  /// NOW were read — see [OpenCodeShellRun] for exactly what is NOT
  /// guaranteed. The loop is bounded by [_maxShellPolls] polls with a
  /// [_sleeper] pause between them.
  Future<OpenCodeShellRun> runShell({
    required String baseUrl,
    required String password,
    required String command,
    String? cwd,
    int? timeoutMs,
  }) async {
    final String base = normalizeOpenCodeBase(baseUrl);
    final http.Response created = await _postJson(
      Uri.parse('$base/api/shell'),
      password,
      <String, Object?>{
        'command': command,
        if (cwd != null) 'cwd': cwd,
        if (timeoutMs != null) 'timeout': timeoutMs,
      },
    );
    _expectStatus(created, 'shell start');
    final Map<String, Object?> info =
        _asMap(_unwrapData(_decodeTolerant(created.body)));
    final Object? createdExit = info['exit'];
    final int? exitCode = createdExit is int ? createdExit : null;
    final Object? id = info['id'];
    if (id is! String || id.isEmpty) {
      // The create succeeded but named no shell id, so the output
      // endpoint cannot be addressed at all — the run reports what was
      // verifiable and nothing more (an honest empty output, never a
      // guess).
      return OpenCodeShellRun(output: '', exitCode: exitCode);
    }
    return _drainShellOutput(
      base: base,
      password: password,
      shellId: id,
      initialExitCode: exitCode,
    );
  }

  /// Reads the shell's captured output via the digest's cursor
  /// protocol until the capture is drained (cursor at `size`, nothing
  /// `truncated`), a terminal shell `status` is echoed inside an
  /// output envelope, or [_maxShellPolls] is hit. One read is the
  /// minimum; the digest's completion vocabulary (status, exit) is
  /// honored only where the server actually echoes it.
  Future<OpenCodeShellRun> _drainShellOutput({
    required String base,
    required String password,
    required String shellId,
    required int? initialExitCode,
  }) async {
    final StringBuffer output = StringBuffer();
    int cursor = 0;
    int? exitCode = initialExitCode;
    for (int poll = 0; poll < _maxShellPolls; poll++) {
      final http.Response response = await _get(
        Uri.parse(
          '$base/api/shell/${Uri.encodeComponent(shellId)}'
          '/output?cursor=$cursor',
        ),
        password,
      );
      _expectStatus(response, 'shell output read');
      final Map<String, Object?> data =
          _asMap(_unwrapData(_decodeTolerant(response.body)));
      final Object? chunk = data['output'];
      if (chunk is String) output.write(chunk);
      final Object? nextCursor = data['cursor'];
      if (nextCursor is int) {
        cursor = nextCursor;
      } else if (chunk is String) {
        cursor += utf8.encode(chunk).length;
      }
      final Object? exit = data['exit'];
      if (exit is int) exitCode = exit;
      final Object? status = data['status'];
      if (status is String && status != 'running') break;
      final Object? size = data['size'];
      final Object? truncated = data['truncated'];
      final bool moreBuffered =
          truncated == true || (size is int && cursor < size);
      if (!moreBuffered) break;
      await _sleeper();
    }
    return OpenCodeShellRun(output: output.toString(), exitCode: exitCode);
  }

  /// Basic-auth headers — the username is always [kOpenCodeUsername]
  /// via [openCodeBasicAuthHeader]; the password is the server's
  /// OPENCODE_PASSWORD.
  Map<String, String> _authHeaders(String password) =>
      <String, String>{'authorization': openCodeBasicAuthHeader(password)};

  /// Runs one request on the right transport — the injected test
  /// client as-is, otherwise a throwaway [http.Client] closed here —
  /// bounded by [requestTimeout]. Transport failures and timeouts
  /// surface as [OpenCodeVmException] with no status code.
  Future<http.Response> _request(
    Future<http.Response> Function(http.Client client) send,
  ) async {
    Future<http.Response> run(http.Client client) async {
      try {
        return await send(client).timeout(requestTimeout);
      } on TimeoutException {
        throw const OpenCodeVmException('request timed out');
      } catch (e) {
        throw OpenCodeVmException('transport failure: $e');
      }
    }

    final http.Client? injected = _injected;
    if (injected != null) {
      return run(injected);
    }
    final http.Client throwaway = http.Client();
    try {
      return await run(throwaway);
    } finally {
      throwaway.close();
    }
  }

  /// GET with auth headers only.
  Future<http.Response> _get(Uri uri, String password) => _request(
        (http.Client client) =>
            client.get(uri, headers: _authHeaders(password)),
      );

  /// POST with a JSON body and the JSON content type.
  Future<http.Response> _postJson(
    Uri uri,
    String password,
    Map<String, Object?> body,
  ) => _request(
        (http.Client client) => client.post(
          uri,
          headers: <String, String>{
            ..._authHeaders(password),
            'content-type': 'application/json',
          },
          body: jsonEncode(body),
        ),
      );

  /// POST with a raw octet-stream body.
  Future<http.Response> _postBytes(
    Uri uri,
    String password,
    List<int> bytes,
  ) => _request(
        (http.Client client) => client.post(
          uri,
          headers: <String, String>{
            ..._authHeaders(password),
            'content-type': 'application/octet-stream',
          },
          body: bytes,
        ),
      );

  /// Throws [OpenCodeVmException] unless the response is a success.
  /// [what] names the operation in the message; [only200] tightens the
  /// contract to exactly HTTP 200 (endpoints whose digest documents
  /// no other success status).
  void _expectStatus(
    http.Response response,
    String what, {
    bool only200 = false,
  }) {
    final int code = response.statusCode;
    final bool ok = only200 ? code == 200 : code >= 200 && code < 300;
    if (!ok) {
      throw OpenCodeVmException(
        '$what failed (HTTP $code)',
        statusCode: code,
      );
    }
  }
}

/// Best-effort JSON decode: an empty body or any parse failure is an
/// unknown shape (null) — callers degrade, they never guess.
Object? _decodeTolerant(String body) {
  if (body.isEmpty) return null;
  try {
    return jsonDecode(body);
  } catch (_) {
    // Not JSON — an unknown shape, not a failure to report.
    return null;
  }
}

/// The digest's envelope family: a bare schema, `{'data': …}` or
/// `{'location': …, 'data': …}`. Returns the schema node — or the
/// original JSON when no `data` wrapper is present.
Object? _unwrapData(Object? json) {
  if (json is Map && json['data'] != null) return json['data'];
  return json;
}

/// The JSON node as a `Map<String, Object?>`, or an empty map when the
/// node is not a map — callers key into it freely.
Map<String, Object?> _asMap(Object? node) =>
    node is Map<String, Object?> ? node : const <String, Object?>{};

/// Percent-encodes each `/`-separated segment of [path] — the fs read
/// endpoint takes the path as the raw wildcard tail after
/// `/api/fs/read/`.
String _encodeFsTail(String path) =>
    path.split('/').map(Uri.encodeComponent).join('/');

/// List-form active-session entries: strings pass through, maps
/// contribute their string `id`, anything else is skipped.
List<String> _activeIdsFromList(List<Object?> entries) {
  final List<String> ids = <String>[];
  for (final Object? entry in entries) {
    if (entry is String) {
      ids.add(entry);
    } else if (entry is Map) {
      final Object? id = entry['id'];
      if (id is String) ids.add(id);
    }
  }
  return ids;
}

/// Per-file diff entries: a string `path` wins, else a string `name`;
/// every other entry is skipped. An unknown overall shape yields an
/// empty list — a parse never throws.
List<String> _diffFileNames(Object? payload) {
  if (payload is! List) return const <String>[];
  final List<String> files = <String>[];
  for (final Object? entry in payload) {
    if (entry is! Map) continue;
    final Object? path = entry['path'];
    if (path is String) {
      files.add(path);
      continue;
    }
    final Object? name = entry['name'];
    if (name is String) files.add(name);
  }
  return files;
}
