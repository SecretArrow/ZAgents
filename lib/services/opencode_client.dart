import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'llm_client.dart';
import 'wire_transports.dart';

/// OpenCode Serve transport — v1.55.0.
///
/// `opencode serve` (https://opencode.ai) boots a local HTTP server — the
/// v2 API, verified live against OpenCode 2.5.1 — that runs the FULL
/// OpenCode agent on the machine where it runs: session-scoped runs, its
/// own tool loop, interrupt support and long-poll completion
/// notifications. [OpenCodeServeClient] speaks that protocol as an
/// [LlmClient], so a local OpenCode install becomes another provider
/// preset: base URL like `http://127.0.0.1:4096` (no `/api` suffix —
/// this transport appends the real paths itself), the OPENCODE_PASSWORD
/// as the API key, model `providerID/modelID` (empty = server default).
///
/// ## Session-per-call
///
/// The app is stateless exactly like its OpenAI path: every [complete]
/// call carries the whole history in `messages`. OpenCode Serve is
/// session-oriented instead — a run lives in a server-side session — so
/// every call creates a FRESH session, flattens the OpenAI-shaped
/// message list into ONE prompt text ([flattenOpenCodePrompt]) and posts
/// it as the user message, then deletes the session once the answer has
/// been read (best effort, on success/failure/abort alike). No history
/// is left server-side; two chats can never bleed into each other.
///
/// ## Tools: intentionally NOT forwarded
///
/// The `tools` argument of [complete] is deliberately ignored: the
/// server-side agent runs its own (much richer) tool loop, and feeding
/// it our client-side tool specs would double up tool execution. The
/// answer comes back as FINAL TEXT — an [AssistantTurn] with no tool
/// calls, which the agent loop treats as a plain finished turn. Likewise
/// [LlmConfig.maxTokens] is not forwarded: the server-side agent manages
/// its own budgets.
///
/// ## Completion: long-poll + read, not SSE
///
/// v1 of this transport does not attach to the event stream. After the
/// prompt it long-polls `POST /api/experimental/session/{id}/wait`
/// (client-side 10-minute timeout — the endpoint itself never times
/// out) until the agent goes idle, then reads the message list
/// ascending. The final answer is the LAST assistant message with
/// `time.completed` set, its `text` content parts concatenated
/// (reasoning/tool parts skipped). A known server race — a wait called
/// in the ~5ms window before the run flips to `running` answers 204
/// immediately — is covered by waiting again, bounded to 3 wait/read
/// rounds.
///
/// ## Abort
///
/// `shouldAbort` is checked between every step. On abort the transport
/// POSTs `/api/session/{id}/interrupt`, re-reads the messages, keeps
/// whatever partial assistant text exists and throws [LlmAbortedException]
/// with it — the session delete still runs from the shared `finally`.
/// The WAIT is the one long await, so it is also force-breakable: the
/// per-call HTTP client is registered with [registerLiveStream], and
/// [LlmClient.forceCancel] closes the socket mid-poll exactly like it
/// tears down a stalled stream on the other transports.
///
/// ## Auth & errors
///
/// Auth is HTTP Basic on every request, the username ALWAYS
/// `opencode` ([kOpenCodeUsername]) and the password being the
/// OPENCODE_PASSWORD the server was started with (401 → "wrong
/// password" hint, permanent — the auto-retry logic never retries it).
/// Network failures translate to "Could not connect to the OpenCode
/// Serve server at `<base>`" and timeouts to a "request timeout."
/// message — both phrasings are recognized by [isRetryableLlmError],
/// so the existing auto-retry keeps classifying them retryable.

/// The Basic-auth username OpenCode Serve expects — literally always
/// `opencode`, regardless of what the user configured elsewhere.
const String kOpenCodeUsername = 'opencode';

/// Session title for sessions this client creates. Purely cosmetic on
/// the server (session list), but it makes ZAgents-created sessions
/// identifiable when someone inspects `opencode` locally.
const String kOpenCodeSessionTitle = 'ZAgents';

/// Bounded wait/read rounds inside one [OpenCodeServeClient.complete]
/// call. One round is the safety net for the ~5ms flip race (see the
/// library doc); a run that is healthy never needs round two, and a
/// run that produced neither an answer nor the run-end idle marker
/// after three rounds is declared answerless.
const int _maxWaitRounds = 3;

/// Builds the `Authorization: Basic …` header value for [password]. The
/// username part is ALWAYS [kOpenCodeUsername]; the password is the
/// OPENCODE_PASSWORD of the server. An empty password still builds a
/// syntactically valid header — the server then answers 401, which
/// [OpenCodeServeClient] translates into the password hint. Pure
/// function — unit-tested directly.
String openCodeBasicAuthHeader(String password) =>
    'Basic ${base64.encode(utf8.encode('$kOpenCodeUsername:$password'))}';

/// Normalized OpenCode Serve base URL: whitespace and trailing slashes
/// stripped, path (if any) preserved, NO `/api` segment appended — the
/// endpoint builders in this file spell the `/api/...` paths out. Pure
/// function — unit-tested directly.
String normalizeOpenCodeBase(String baseUrl) =>
    baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

/// A parsed `providerID/modelID` model reference, e.g.
/// `anthropic/claude-sonnet-4-5` or `opencode/big-pickle` — the shape
/// OpenCode Serve's v2 API expects in the session-create body.
class OpenCodeModelRef {
  const OpenCodeModelRef({required this.providerID, required this.id});

  /// The provider segment (before the first `/`), e.g. `anthropic`.
  final String providerID;

  /// The model id segment (after the first `/`), e.g.
  /// `claude-sonnet-4-5`. May itself contain slashes (only the FIRST
  /// `/` splits).
  final String id;

  /// The reference as the user typed it, `providerID/id`.
  String get joined => '$providerID/$id';

  /// The wire shape for the session-create body's `model` field.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'providerID': providerID,
    'id': id,
  };

  @override
  String toString() => joined;
}

/// Parses a raw model string into an [OpenCodeModelRef] by splitting on
/// the FIRST `/` only: `anthropic/claude-sonnet-4-5` → providerID
/// `anthropic`, id `claude-sonnet-4-5`; `a/b/c` → providerID `a`, id
/// `b/c`. Anything without a usable `/` (no slash, empty pieces, blank
/// input) answers null — the caller then creates the session without a
/// model and the server picks its default. Pure function — unit-tested
/// directly.
OpenCodeModelRef? tryParseOpenCodeModelRef(String raw) {
  final String s = raw.trim();
  if (s.isEmpty) return null;
  final int slash = s.indexOf('/');
  if (slash <= 0 || slash == s.length - 1) return null;
  return OpenCodeModelRef(
    providerID: s.substring(0, slash),
    id: s.substring(slash + 1),
  );
}

/// Flattens the OpenAI-shaped [messages] into the ONE prompt text the
/// OpenCode prompt endpoint accepts (it takes a single `text` string;
/// v1-style `parts` arrays are rejected 400). System messages come
/// first under one `System context:` label, then every other message
/// in order labeled by role (`User:` / `Assistant:` / `Tool result:`),
/// the final message last — mirroring the sender's own reading order.
/// Defensive about content: a String passes through, array-shaped
/// content contributes its `text` parts only (images and other blocks
/// are skipped), and messages that stringify to nothing are dropped.
/// Pure function — unit-tested directly.
String flattenOpenCodePrompt(List<Map<String, dynamic>> messages) {
  final List<String> systemTexts = <String>[];
  final List<String> turns = <String>[];
  for (final Map<String, dynamic> message in messages) {
    final String role = (message['role']?.toString() ?? '')
        .trim()
        .toLowerCase();
    final String text = _stringifyContent(message['content']).trim();
    if (text.isEmpty) continue;
    if (role == 'system') {
      systemTexts.add(text);
    } else {
      turns.add('${_turnLabel(role)}: $text');
    }
  }
  final List<String> blocks = <String>[
    if (systemTexts.isNotEmpty) 'System context: ${systemTexts.join('\n\n')}',
    ...turns,
  ];
  return blocks.join('\n\n');
}

/// Label for one non-system turn in the flattened prompt. `tool` is the
/// spec'd `Tool result:` rendering; unknown roles fall back to their
/// capitalized name so nothing in the history is silently lost.
String _turnLabel(String role) {
  switch (role) {
    case 'user':
      return 'User';
    case 'assistant':
      return 'Assistant';
    case 'tool':
      return 'Tool result';
  }
  if (role.isEmpty) return 'Message';
  return role[0].toUpperCase() + role.substring(1);
}

/// Stringifies one message `content`: a String passes through, a List
/// contributes only its `{'type': 'text', 'text': …}` parts (plus bare
/// strings), anything else stringifies defensively. Images and other
/// content blocks are intentionally skipped.
String _stringifyContent(Object? content) {
  if (content is String) return content;
  if (content is List) {
    final StringBuffer buffer = StringBuffer();
    for (final Object? part in content) {
      if (part is Map<String, dynamic>) {
        final Object? type = part['type'];
        if (type == 'text' || (type == null && part['text'] != null)) {
          final Object? text = part['text'];
          if (text != null) buffer.write(text.toString());
        }
      } else if (part is String) {
        buffer.write(part);
      }
    }
    return buffer.toString();
  }
  return content?.toString() ?? '';
}

/// Client for an `opencode serve` v2 endpoint. See the library doc
/// comment above for the full design rationale; the flow inside
/// [complete] is:
///
/// 1. create the session (`POST /api/session`, model ref parsed from
///    [LlmConfig.model], omitted entirely when unparseable);
/// 2. post the flattened prompt (`POST /api/session/{id}/prompt`,
///    body `{'text': …}` — the `parts` array shape is never sent);
/// 3. wait/read rounds: long-poll the run end
///    (`POST /api/experimental/session/{id}/wait`), then read
///    `GET /api/session/{id}/message?order=asc&limit=200` and look for
///    a NEW completed assistant message;
/// 4. extract the final answer (last completed assistant after our
///    prompt, text parts concatenated) or surface the idle `failed`
///    error;
/// 5. delete the session (`DELETE /api/session/{id}`) — always, from
///    the shared `finally`.
class OpenCodeServeClient extends LlmClient {
  // `client` must be forwarded to the super constructor AND mirrored into
  // `_injected` below — one parameter, two destinations, so it cannot be
  // a plain super parameter.
  // ignore: use_super_parameters
  OpenCodeServeClient({http.Client? client})
    : _injected = client,
      super(client: client);

  /// Mirrors the base class's private injected-transport field so this
  /// transport reuses the same test double across all of its requests.
  final http.Client? _injected;

  /// Per-request timeout for the short endpoints (session create,
  /// prompt, message reads, interrupt, delete, info). Tests may shorten
  /// it to exercise the timeout translation quickly.
  static Duration requestTimeout = const Duration(seconds: 20);

  /// Timeout for the `/experimental/session/{id}/wait` long poll. The
  /// endpoint has NO server-side timeout, so the client must bound the
  /// wait itself — ten minutes covers the slowest tool runs. A stalled
  /// run is force-broken earlier through [LlmClient.forceCancel].
  static Duration waitTimeout = const Duration(minutes: 10);

  /// The HTTP client for one [complete] call: the injected test double
  /// when present, else a dedicated fresh client (closed in [complete]'s
  /// `finally` — matching the base transports' socket hygiene).
  http.Client _clientForCall() => _injected ?? http.Client();

  /// Runs one turn through the OpenCode Serve protocol. [tools] is
  /// intentionally ignored — the server-side agent runs its own tool
  /// loop, so our tool specs are never forwarded; the answer comes
  /// back as final text (see the class doc). The per-call client is
  /// registered under [cancelKey] so a stalled WAIT (the one long
  /// await) is force-breakable like a stalled stream.
  @override
  Future<AssistantTurn> complete({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    Object? cancelKey,
  }) async {
    if (shouldAbort?.call() ?? false) {
      throw const LlmAbortedException('');
    }
    final String base = normalizeOpenCodeBase(config.baseUrl);
    final http.Client callClient = _clientForCall();
    final bool ownsClient = _injected == null;
    if (cancelKey != null) LlmClient.registerLiveStream(cancelKey, callClient);
    try {
      return await _runTurn(
        callClient: callClient,
        base: base,
        config: config,
        messages: messages,
        onDelta: onDelta,
        shouldAbort: shouldAbort,
      );
    } finally {
      if (cancelKey != null) {
        LlmClient.unregisterLiveStream(cancelKey, callClient);
      }
      if (ownsClient) {
        try {
          callClient.close();
        } catch (_) {
          // Never let transport cleanup mask the actual result.
        }
      }
    }
  }

  /// Connectivity probe: `GET {base}/api/info`, answering the server's
  /// `version` string (e.g. '2.5.1') or null when the server is
  /// unreachable, refuses auth or does not report a version. Advisory
  /// only — never throws — so preset-editor UI and tests can call it
  /// freely.
  Future<String?> probeVersion({
    required String baseUrl,
    required String password,
  }) async {
    final String base = normalizeOpenCodeBase(baseUrl);
    final http.Client client = _injected ?? http.Client();
    final bool ownsClient = _injected == null;
    try {
      final http.Response response = await client
          .get(
            Uri.parse('$base/api/info'),
            headers: _authHeaders(password, json: false),
          )
          .timeout(requestTimeout);
      if (response.statusCode != 200) return null;
      final Map<String, dynamic>? info = asJsonMap(
        tryDecodeJson(response.body),
      );
      final String? version = info?['version']?.toString();
      return (version == null || version.isEmpty) ? null : version;
    } catch (_) {
      return null; // A probe has no failure mode worth throwing for.
    } finally {
      if (ownsClient) {
        try {
          client.close();
        } catch (_) {
          // Best-effort cleanup only.
        }
      }
    }
  }

  /// The full session-per-call turn. The session delete lives in the
  /// `finally`, so it runs on the success, failure and abort paths
  /// alike — a session is never left behind.
  Future<AssistantTurn> _runTurn({
    required http.Client callClient,
    required String base,
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
  }) async {
    final String password = config.apiKey;
    final OpenCodeModelRef? modelRef = tryParseOpenCodeModelRef(config.model);
    final String sessionId = await _createSession(
      callClient,
      base: base,
      password: password,
      modelRef: modelRef,
    );
    try {
      if (_abortRequested(shouldAbort)) {
        await _abortRun(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
        );
      }
      final String promptText = flattenOpenCodePrompt(messages);
      final String? promptMessageId = await _promptSession(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        text: promptText,
      );
      if (_abortRequested(shouldAbort)) {
        await _abortRun(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
        );
      }

      // Wait/read rounds. A wait answered in the ~5ms window before the
      // run flips to `running` returns 204 immediately — a read that
      // shows neither a new completed assistant message nor the run-end
      // idle marker therefore needs one more wait (bounded above).
      List<Map<String, dynamic>> history = const <Map<String, dynamic>>[];
      int answerIndex = -1;
      for (int round = 0; round < _maxWaitRounds; round++) {
        await _waitIdle(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
        );
        if (_abortRequested(shouldAbort)) {
          await _abortRun(
            callClient,
            base: base,
            password: password,
            sessionId: sessionId,
          );
        }
        history = await _readMessages(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
        );
        if (_abortRequested(shouldAbort)) {
          await _abortRun(
            callClient,
            base: base,
            password: password,
            sessionId: sessionId,
          );
        }
        final int promptIndex = _indexOfMessageId(history, promptMessageId);
        answerIndex = _answerIndexAfter(history, promptIndex);
        // The idle marker is appended when the run ENDS. If it is there
        // without an answer, waiting again cannot produce more
        // messages — extract and let the failure mapping speak.
        if (answerIndex >= 0 || _idleAfter(history, promptIndex)) break;
      }

      // Final answer: the LAST assistant message after our prompt with
      // `time.completed` set, its text parts concatenated.
      if (answerIndex >= 0) {
        final Map<String, dynamic> answer = history[answerIndex];
        final String text = _assistantText(answer);
        if (text.trim().isNotEmpty) {
          // v1 surfaces the finished text as ONE delta — enough for the
          // streaming-style UIs to render something (no SSE polling).
          onDelta?.call(text);
          return AssistantTurn(content: text, usage: _tokensOf(answer));
        }
      }
      final String? failure = _failedIdleMessage(history);
      if (failure != null) {
        throw LlmException('OpenCode Serve: $failure');
      }
      throw LlmException('OpenCode Serve: the agent produced no text answer.');
    } finally {
      await _deleteSessionBestEffort(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
      );
    }
  }

  /// True when the caller asked for an abort at this moment.
  bool _abortRequested(bool Function()? shouldAbort) =>
      shouldAbort?.call() ?? false;

  /// Creates the session for this turn. [modelRef] null (empty or
  /// unparseable model) means the body omits `model` entirely and the
  /// server picks its default. Model refs are NOT validated at create
  /// time by the server — a bogus ref only fails later, at the run.
  Future<String> _createSession(
    http.Client callClient, {
    required String base,
    required String password,
    OpenCodeModelRef? modelRef,
  }) async {
    final Map<String, dynamic> body = <String, dynamic>{
      'title': kOpenCodeSessionTitle,
      if (modelRef != null) 'model': modelRef.toJson(),
    };
    final http.Response response = await _post(
      callClient,
      Uri.parse('$base/api/session'),
      body: await encodeBodyOffIsolate(body),
      base: base,
      password: password,
    );
    final Map<String, dynamic>? envelope = asJsonMap(
      tryDecodeJson(response.body),
    );
    final String? id = asJsonMap(envelope?['data'])?['id']?.toString();
    if (id == null || id.isEmpty) {
      throw LlmException('OpenCode Serve: session creation returned no id.');
    }
    return id;
  }

  /// Posts the flattened prompt; answers the created user message's id
  /// (null when the envelope is unusable — the answer lookup then
  /// tolerates the whole list instead).
  Future<String?> _promptSession(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
    required String text,
  }) async {
    final http.Response response = await _post(
      callClient,
      Uri.parse('$base/api/session/$sessionId/prompt'),
      body: await encodeBodyOffIsolate(<String, dynamic>{'text': text}),
      base: base,
      password: password,
    );
    final Map<String, dynamic>? envelope = asJsonMap(
      tryDecodeJson(response.body),
    );
    return asJsonMap(envelope?['data'])?['id']?.toString();
  }

  /// Long-polls until the server-side agent goes idle (204, empty
  /// body). Bounded by [waitTimeout] on the client side only.
  Future<void> _waitIdle(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
  }) async {
    await _post(
      callClient,
      Uri.parse('$base/api/experimental/session/$sessionId/wait'),
      base: base,
      password: password,
      timeout: waitTimeout,
    );
  }

  /// Reads the session's messages ascending (the run-end state is the
  /// tail). Unusable envelopes answer an empty list — the wait/read loop
  /// then simply waits another round.
  Future<List<Map<String, dynamic>>> _readMessages(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
  }) async {
    final http.Response response = await _get(
      callClient,
      Uri.parse('$base/api/session/$sessionId/message?order=asc&limit=200'),
      base: base,
      password: password,
    );
    final Object? data = asJsonMap(tryDecodeJson(response.body))?['data'];
    if (data is! List) return const <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];
    for (final Object? entry in data) {
      final Map<String, dynamic>? message = asJsonMap(entry);
      if (message != null) messages.add(message);
    }
    return messages;
  }

  /// Interrupts the run — best-effort by design: a failed interrupt
  /// must never mask the abort it supports.
  Future<void> _interruptRun(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
  }) async {
    try {
      await _post(
        callClient,
        Uri.parse('$base/api/session/$sessionId/interrupt'),
        base: base,
        password: password,
      );
    } catch (_) {
      // Best-effort: the abort still proceeds with the partial read.
    }
  }

  /// Deletes the session — best-effort cleanup, errors swallowed so the
  /// actual turn result (answer, failure or abort) is what surfaces.
  Future<void> _deleteSessionBestEffort(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
  }) async {
    try {
      await _delete(
        callClient,
        Uri.parse('$base/api/session/$sessionId'),
        base: base,
        password: password,
      );
    } catch (_) {
      // Never let cleanup mask the turn's own result.
    }
  }

  /// The abort path: interrupt the run, read the messages one last time
  /// and keep whatever partial assistant text exists (may be ''). The
  /// session delete still runs from `_runTurn`'s `finally`. Always
  /// throws [LlmAbortedException] — the caller never continues.
  Future<Never> _abortRun(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
  }) async {
    String partial = '';
    try {
      await _interruptRun(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
      );
      final List<Map<String, dynamic>> messages = await _readMessages(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
      );
      // Partial: the LAST assistant message, completed or not, its
      // text parts only.
      partial = _lastAssistantText(messages);
    } catch (_) {
      // Best-effort partial recovery — '' is a legitimate partial.
    }
    throw LlmAbortedException(partial);
  }

  /// The last assistant message's concatenated text parts, or '' when
  /// the list has no assistant message at all.
  String _lastAssistantText(List<Map<String, dynamic>> messages) {
    for (int i = messages.length - 1; i >= 0; i--) {
      if (messages[i]['type'] == 'assistant') {
        return _assistantText(messages[i]);
      }
    }
    return '';
  }

  /// Concatenated `text` parts of an assistant message's content —
  /// `reasoning` and `tool` parts are skipped by design.
  String _assistantText(Map<String, dynamic> message) =>
      _stringifyContent(message['content']);

  /// True when the message is an assistant message whose
  /// `time.completed` is set — the run finished THIS message.
  bool _hasCompleted(Map<String, dynamic> message) =>
      asJsonMap(message['time'])?['completed'] != null;

  /// Index of the message with [id], or -1 when absent/[id] null.
  int _indexOfMessageId(List<Map<String, dynamic>> messages, String? id) {
    if (id == null) return -1;
    for (int i = 0; i < messages.length; i++) {
      if (messages[i]['id']?.toString() == id) return i;
    }
    return -1;
  }

  /// Index of the LAST completed assistant message after
  /// [promptIndex] — the final answer — or -1 when none exists.
  int _answerIndexAfter(List<Map<String, dynamic>> messages, int promptIndex) {
    for (int i = messages.length - 1; i > promptIndex; i--) {
      if (messages[i]['type'] == 'assistant' && _hasCompleted(messages[i])) {
        return i;
      }
    }
    return -1;
  }

  /// True when a run-end idle marker sits after [promptIndex]. A fresh
  /// session only ever sees OUR run's marker, so this is unambiguous.
  bool _idleAfter(List<Map<String, dynamic>> messages, int promptIndex) {
    for (int i = promptIndex + 1; i < messages.length; i++) {
      if (messages[i]['type'] == 'idle') return true;
    }
    return false;
  }

  /// The idle `failed` outcome's server error message (prefixed by the
  /// caller), a fallback line for a blank one, or null when no failed
  /// idle exists.
  String? _failedIdleMessage(List<Map<String, dynamic>> messages) {
    for (final Map<String, dynamic> message in messages) {
      if (message['type'] != 'idle' || message['outcome'] != 'failed') {
        continue;
      }
      final String? text = asJsonMap(message['error'])?['message']?.toString();
      if (text == null || text.isEmpty) return 'the run failed.';
      return text;
    }
    return null;
  }

  /// Token usage from an assistant message's v2 `tokens` object
  /// (`input`/`output`; `reasoning` and `cache` are not billable
  /// tokens in the app's accounting and are ignored), or null when the
  /// shape is unusable.
  TokenUsage? _tokensOf(Map<String, dynamic> message) {
    final Map<String, dynamic>? tokens = asJsonMap(message['tokens']);
    final int? input = asJsonInt(tokens?['input']);
    final int? output = asJsonInt(tokens?['output']);
    if (input == null || output == null) return null;
    return TokenUsage(promptTokens: input, completionTokens: output);
  }

  /// Auth headers for one request; POSTs carry the JSON content type
  /// the server REQUIRES (a body without it is answered 415).
  Map<String, String> _authHeaders(String password, {required bool json}) =>
      <String, String>{
        'authorization': openCodeBasicAuthHeader(password),
        if (json) 'content-type': 'application/json',
      };

  /// Guards one HTTP call: timeouts translate to a retryable
  /// "request timeout." [LlmException] (message-based so
  /// [isRetryableLlmError] classifies it via its `timeout` check), any
  /// transport failure to a retryable "Could not connect …" message.
  Future<T> _guarded<T>(
    Future<T> Function() run, {
    required String base,
  }) async {
    try {
      return await run();
    } on TimeoutException {
      throw LlmException('OpenCode Serve: request timeout.');
    } catch (e) {
      throw LlmException(
        'Could not connect to the OpenCode Serve server at $base: $e',
      );
    }
  }

  /// POST with [body] (null = empty POST — wait/interrupt) and the
  /// status mapping. POSTs always carry the JSON content type.
  Future<http.Response> _post(
    http.Client callClient,
    Uri url, {
    String? body,
    required String base,
    required String password,
    Duration? timeout,
  }) async {
    final http.Response response = await _guarded(
      () => callClient
          .post(url, headers: _authHeaders(password, json: true), body: body)
          .timeout(timeout ?? requestTimeout),
      base: base,
    );
    return _checkStatus(response);
  }

  /// GET with auth only.
  Future<http.Response> _get(
    http.Client callClient,
    Uri url, {
    required String base,
    required String password,
    Duration? timeout,
  }) async {
    final http.Response response = await _guarded(
      () => callClient
          .get(url, headers: _authHeaders(password, json: false))
          .timeout(timeout ?? requestTimeout),
      base: base,
    );
    return _checkStatus(response);
  }

  /// DELETE with auth only.
  Future<http.Response> _delete(
    http.Client callClient,
    Uri url, {
    required String base,
    required String password,
    Duration? timeout,
  }) async {
    final http.Response response = await _guarded(
      () => callClient
          .delete(url, headers: _authHeaders(password, json: false))
          .timeout(timeout ?? requestTimeout),
      base: base,
    );
    return _checkStatus(response);
  }

  /// Maps error statuses: 401 becomes the actionable wrong-password
  /// hint (permanent — never auto-retried); other statuses surface the
  /// server's own JSON `message` when present, else the (truncated)
  /// raw body. Everything is prefixed `OpenCode Serve: `.
  http.Response _checkStatus(http.Response response) {
    if (response.statusCode == 401) {
      throw LlmException(
        'OpenCode Serve: wrong password (OPENCODE_PASSWORD on the server).',
        statusCode: 401,
      );
    }
    if (response.statusCode >= 400) {
      final Object? serverMessage = asJsonMap(
        tryDecodeJson(response.body),
      )?['message'];
      final String body = response.body.trim();
      String message = 'HTTP ${response.statusCode}';
      if (body.isNotEmpty) {
        message = truncateForError(body);
      }
      final String? fromServer = serverMessage?.toString();
      if (fromServer != null && fromServer.isNotEmpty) {
        message = fromServer;
      }
      throw LlmException(
        'OpenCode Serve: $message',
        statusCode: response.statusCode,
      );
    }
    return response;
  }
}
