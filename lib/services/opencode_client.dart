import 'dart:async';
import 'dart:convert';
import 'dart:isolate' show Isolate;

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'llm_client.dart';
import 'opencode_session_registry.dart';
import 'opencode_task_model.dart';
import 'wire_transports.dart';

/// OpenCode Serve transport — v1.56.0.
///
/// `opencode serve` (https://opencode.ai) boots a local HTTP server — the
/// v2 API, verified live against OpenCode 2.5.1 — that runs the FULL
/// OpenCode agent on the machine where it runs: persistent sessions with
/// server-side conversation context, live SSE event streaming, its own
/// tool loop, interrupt support and long-poll completion notifications.
/// [OpenCodeServeClient] speaks that protocol as an [LlmClient], so a
/// local OpenCode install becomes another provider preset: base URL
/// like `http://127.0.0.1:4096` (no `/api` suffix — this transport
/// appends the real paths itself), the OPENCODE_PASSWORD as the API key,
/// model `providerID/modelID` (empty = server default).
///
/// ## Persistent sessions — official-client parity
///
/// The official opencode app keeps ONE server-side session per
/// conversation and lets the SERVER own the context: it stores every
/// turn, auto-generates the session title from the first message and
/// accounts usage per session. v1.56.0 mirrors exactly that: a
/// completion whose [LlmConfig.conversationKey] is non-null (the agent
/// loop passes the chat's session id) reuses ONE persistent server-side
/// session, remembered in [OpenCodeSessionRegistry] (prefs-backed, per
/// conversation key), and sends ONLY the new user message each turn —
/// the last `user` message's text parts as `text` plus its images as
/// `data:` URI `files` entries. No history flattening, and no session
/// delete at turn end: the server keeps the context, the title and the
/// token accounting, exactly like the official app.
///
/// Two reconciliations keep a remembered session honest: the stored
/// provider/model pair is refreshed when the preset's model changed
/// since the session was created (best-effort
/// `POST /api/session/{id}/model` before prompting), and a 404 on the
/// remembered id — the server restarted or its storage was wiped —
/// self-heals: the binding is forgotten, a FRESH session is created,
/// saved under the same conversation key and the prompt retried once.
///
/// Ephemeral calls (null conversation key — title composer, polishers,
/// cron side calls) keep the v1.55 flow: a throwaway session titled
/// ZAgents, the whole history flattened into ONE prompt text
/// ([flattenOpenCodePrompt]) and the session deleted best-effort at the
/// end — no server-side residue, no cross-talk between side calls.
///
/// ## Live streaming: SSE first, long-poll fallback
///
/// After a successful prompt this transport attaches to the event bus
/// (`GET /api/event?types=…` — repeated `types` query parameters, a
/// comma list is REJECTED by the endpoint — with Basic auth and
/// `Accept: text/event-stream`). Frames split on `\n\n`; `:`-prefixed
/// heartbeat lines (the server sends one every 15s) are skipped. Our
/// session's `session.text.delta` events stream the answer LIVE into
/// [complete]'s `onDelta` — the chat UI types along with the agent,
/// exactly like the official app's transcript — and
/// `session.execution.succeeded|failed|interrupted` end the wait: the
/// message list is read once and the final answer extracted with the
/// v1.55 recipe (last completed assistant after our prompt, text parts
/// concatenated). `reasoning.delta` events are dropped deliberately (the
/// chat UI has no reasoning surface yet — see the follower's doc);
/// usage updates and retry chatter are bookkeeping only.
///
/// The stream is a convenience, never a dependency. Whenever it proves
/// unhealthy — connect error or non-200, the stream ending or erroring
/// mid-turn, going silent past the 120s idle watchdog (a healthy bus
/// heartbeats every 15s), or the overall 10-minute turn cap — the turn
/// hands to the v1.55 long-poll core: bounded `wait` + read rounds. A
/// turn that streamed live deltas never re-emits its whole text at the
/// end; a fallback turn emits the finished text as ONE delta, the v1.55
/// behavior. And if the stream attaches but no `execution.started`
/// arrives within 3 seconds — the answer completed before the stream
/// opened; the bus never replays past events — ONE message read settles
/// the turn immediately.
///
/// ## Abort / interrupt
///
/// `shouldAbort` is polled at every step boundary and between SSE
/// events (the stream loop waits in bounded ticks). On abort the stream
/// is cancelled, the run is interrupted (`POST
/// /api/session/{id}/interrupt` — the same call the official app's Stop
/// button makes), the messages are read one last time and whatever
/// partial assistant text exists travels in [LlmAbortedException]. The
/// ephemeral session delete still runs from its `finally`; a persistent
/// session is KEPT for the next turn. The WAIT and the SSE stream are
/// the long awaits, so the per-call HTTP client is registered with
/// [registerLiveStream] and [LlmClient.forceCancel] tears either down
/// exactly like it force-breaks a stalled stream on the other
/// transports.
///
/// ## Tools: intentionally NOT forwarded
///
/// The `tools` argument of [complete] is deliberately ignored: the
/// server-side agent runs its own (much richer) tool loop, and feeding
/// it our client-side tool specs would double up tool execution. The
/// answer comes back as FINAL TEXT — an [AssistantTurn] with no tool
/// calls, which the agent loop treats as a plain finished turn.
/// Likewise [LlmConfig.maxTokens] is not forwarded: the server-side
/// agent manages its own budgets.
///
/// ## Execution-mode API — v1.57.0
///
/// Task execution (ONE objective delegated to the server, MANY prompt
/// iterations) rides the same machinery through a lower-level
/// surface: [OpenCodeServeClient.ensureSession] resolves the session a
/// task key owns — creating and registering it on a miss, a THROWAWAY
/// unregistered session for a blank key; [OpenCodeServeClient.runTurn]
/// prompts it and answers an [OpenCodeTurnOutcome]: the final text, the
/// token usage and the tool-activity trail, live from the
/// `session.tool.*` events (foreign sessions stay ignored, exactly
/// like foreign text deltas) plus any `tool` parts the final assistant
/// message carries that the bus never reported;
/// [OpenCodeServeClient.interruptSession] and
/// [OpenCodeServeClient.deleteSession] are the bare interrupt/delete
/// requests the runner's stop and cleanup paths need. No 404 self-heal
/// happens inside runTurn — the CALLER forgets the key, re-ensures and
/// retries.
///
/// ## Control mode — v1.65.0
///
/// OpenCode Serve is TWO providers in one, and the user picks which one
/// via Settings → OpenCode control mode (the setting flows in through
/// the constructor's [OpenCodeServeClient.modeReader], re-read on every
/// session create so a mid-flight flip applies to the NEXT turn):
///
/// * [OpenCodeControlMode.fullControl] — the agent REALLY controls the
///   VM: the session is created with an allow-all ruleset that overrides
///   both the agent's defaults and the server's config, so nothing ever
///   blocks on an "ask" that no interactive client is present to answer
///   (a headless `opencode serve` turn that asks would hang until the
///   wait budget runs out). This is the pre-v1.65.0 behavior, now
///   explicit and config-proof.
/// * [OpenCodeControlMode.aiOnly] — the provider behaves like any other
///   LLM provider (OpenRouter, Z.AI, ...): the session carries a
///   deny-all ruleset, which the VERIFIED OpenCode 2.5.1 server turns
///   into a model request with ZERO tools (fully-denied actions are
///   filtered out of the tool catalog before the request is built) —
///   the model just chats. Any hallucinated tool call is denied at
///   execution too, so the VM stays untouched. Task delegation
///   (OpenCodeTaskRunner) refuses to run in this mode.
///
/// The ruleset rides the session-create body in BOTH wire shapes:
/// `permissions` (the 2.x rule `{action, resource, effect}`, verified
/// against OpenCode Serve 2.5.1 — `POST /api/session` accepts it
/// "applied on top of the agent's rules") and `permission` (the 1.x
/// rule `{permission, pattern, action}`, kept for older servers).
/// Each generation's decoder ignores the other key, so one body serves
/// both. A mode flip does NOT try to re-permission an existing server
/// session (the update endpoint is not in the verified digest, and the
/// 1.x endpoint MERGES instead of replacing): the remembered binding is
/// dropped and the next turn creates a FRESH session under the new
/// ruleset — the same self-healing the 404 path already uses.
///
/// ## Delete-chat cleanup
///
/// [forgetOpenCodeSession] unbinds a conversation key and DELETEs its
/// server-side session when the chat is deleted locally (the agent
/// controller wires it into its deleteChat flow) — the context must not
/// outlive its chat. Best-effort by contract; a stale server session is
/// never reused.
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

/// Session title for EPHEMERAL sessions this client creates (side
/// calls). Persistent sessions ship no title at all: the server then
/// auto-generates one from the first message, exactly like it does for
/// the official client.
const String kOpenCodeSessionTitle = 'ZAgents';

/// The event types one turn subscribes to on the event bus
/// (`GET /api/event`). The endpoint takes the `types` filter as
/// REPEATED query parameters — a single comma-joined value is invalid.
/// `session.text.delta` is the live answer stream, the three
/// `session.execution.*` outcomes end the run, and the
/// `session.tool.*` family feeds the v1.57.0 tool-activity trail
/// (execution turns — a chat turn parses them as bookkeeping only);
/// the rest arrive as bookkeeping and are interpreted (or deliberately
/// ignored) by the stream follower.
const List<String> kOpenCodeEventTypes = <String>[
  'session.execution.started',
  'session.execution.succeeded',
  'session.execution.failed',
  'session.execution.interrupted',
  'session.text.started',
  'session.text.delta',
  'session.text.ended',
  'session.reasoning.delta',
  'session.tool.input.started',
  'session.tool.success',
  'session.tool.failed',
  'session.status',
  'session.usage.updated',
];

/// Bounded wait/read rounds inside one fallback completion. One round is
/// the safety net for the ~5ms flip race (a wait called before the run
/// flips to `running` answers 204 immediately); a run that is healthy
/// never needs round two, and a run that produced neither an answer
/// nor the run-end idle marker after three rounds is declared
/// answerless.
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

/// v1.65.0 — how much of the connected VM the OpenCode agent may
/// control. See the library doc's "Control mode" section for the full
/// contract; the mode is a SETTINGS choice, resolved fresh at every
/// session create.
enum OpenCodeControlMode {
  /// Full agent control of the VM (allow-all ruleset, no ask-hangs).
  fullControl,

  /// Plain LLM behavior — zero tools on the request, VM untouched.
  aiOnly,
}

/// Parses a stored control-mode name — [OpenCodeControlMode.fullControl]
/// or [OpenCodeControlMode.aiOnly] — tolerantly: blank input, an
/// unknown name or a null degrades to null (the caller then applies the
/// fullControl default). Pure function — unit-tested directly.
OpenCodeControlMode? tryParseOpenCodeControlMode(String? raw) {
  final String s = raw?.trim() ?? '';
  if (s.isEmpty) return null;
  for (final OpenCodeControlMode mode in OpenCodeControlMode.values) {
    if (mode.name == s) return mode;
  }
  return null;
}

/// The v2.x ruleset rule shape (OpenCode Serve 2.5.1 digest), as sent in
/// the session-create body's `permissions` field.
typedef OpenCodePermissionRuleV2 = Map<String, String>;

/// The 1.x twin, sent in the same body's `permission` field. The 2.x
/// decoder ignores `permission`, the 1.x decoder ignores `permissions` —
/// one body serves both protocol generations.
typedef OpenCodePermissionRuleV1 = Map<String, String>;

/// The permission body fields for [mode], ready to spread into the
/// session-create body:
///
/// * fullControl — `*`/`*` allow in both shapes, plus the one
///   v2-only explicit allow for `artifact_publish` (the single action
///   the VERIFIED 2.5.1 policy refuses to grant through a blanket
///   allow — `explicitActions` match only rules naming the action
///   itself — which would otherwise ask and hang a headless turn). The
///   1.x twin keeps the blanket allow only; 1.x has no such explicit
///   action.
/// * aiOnly — `*`/`*` deny in both shapes: the 2.5.1 server filters
///   every fully-denied action out of the tool catalog (the model
///   never sees a single tool) and denies any attempted call; the 1.x
///   server denies at execute time.
///
/// Pure function — unit-tested directly (the shape is part of the
/// wire contract, so the test pins it byte-for-byte).
Map<String, dynamic> openCodeSessionControlBody(OpenCodeControlMode mode) {
  switch (mode) {
    case OpenCodeControlMode.fullControl:
      return <String, dynamic>{
        'permissions': <OpenCodePermissionRuleV2>[
          <String, String>{'action': '*', 'resource': '*', 'effect': 'allow'},
          <String, String>{
            'action': 'artifact_publish',
            'resource': '*',
            'effect': 'allow',
          },
        ],
        'permission': <OpenCodePermissionRuleV1>[
          <String, String>{
            'permission': '*',
            'pattern': '*',
            'action': 'allow',
          },
        ],
      };
    case OpenCodeControlMode.aiOnly:
      return <String, dynamic>{
        'permissions': <OpenCodePermissionRuleV2>[
          <String, String>{'action': '*', 'resource': '*', 'effect': 'deny'},
        ],
        'permission': <OpenCodePermissionRuleV1>[
          <String, String>{'permission': '*', 'pattern': '*', 'action': 'deny'},
        ],
      };
  }
}

/// v1.57.0 — live tool-activity tap [OpenCodeServeClient.runTurn]
/// forwards each `session.tool.*` event through as it arrives on the
/// event bus.
typedef OpenCodeToolTap = void Function(OpenCodeToolActivity activity);

/// v1.57.0 — one EXECUTION turn's outcome: the final assistant text
/// (the same extraction [OpenCodeServeClient.complete] answers), the
/// token usage of the final assistant message, and the tool-activity
/// trail collected while the turn ran.
class OpenCodeTurnOutcome {
  const OpenCodeTurnOutcome({
    required this.content,
    this.usage,
    this.toolActivities = const <OpenCodeToolActivity>[],
  });

  /// The turn's final assistant text.
  final String content;

  /// Token usage reported by the final assistant message, when the
  /// server reported one.
  final TokenUsage? usage;

  /// Every tool execution observed during the turn — bus events in
  /// arrival order, then any `tool` parts the final message carries
  /// for tools the bus never reported (deduplicated by tool name).
  final List<OpenCodeToolActivity> toolActivities;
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
/// The EPHEMERAL path sends this flattened text; persistent sessions
/// do not flatten at all (the server holds the context). Pure
/// function — unit-tested directly.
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

/// First `{'type': 'text'}` part of a Tool.Content[] payload (the v2
/// shape `session.tool.success` and the message tool parts carry —
/// file parts are skipped): the short human summary a successful tool
/// activity reports, whitespace-trimmed and capped at 120 characters.
/// Null when the payload holds no usable text part. Pure.
String? _firstToolTextPart(Object? content) {
  const int kToolDetailCap = 120;
  if (content is! List) return null;
  for (final Object? part in content) {
    if (part is! Map<String, dynamic>) continue;
    if (part['type']?.toString() != 'text') continue;
    final String text = (part['text']?.toString() ?? '').trim();
    if (text.isEmpty) continue;
    return text.length <= kToolDetailCap
        ? text
        : text.substring(0, kToolDetailCap);
  }
  return null;
}

/// v1.56.0 — best-effort cleanup when a chat is deleted: forget the
/// conversationKey→session binding and DELETE the server-side session so
/// its context does not outlive the chat. Never throws (caller guards
/// anyway); network/auth failures are swallowed — a stale server session
/// is harmless, it is never reused.
///
/// The endpoint is the one OpenCode request this file can issue WITHOUT
/// an [LlmConfig]: [baseUrl]/[password] when given, else the endpoint
/// recorded by the most recent [OpenCodeServeClient] request (the
/// registry deliberately stores no server address — a provider switch
/// after the last turn just makes the DELETE miss, which is swallowed
/// anyway). [client] is a test seam for the scripted server; production
/// leaves it null and a fresh throwaway client (20s timeout, closed
/// afterwards) issues the DELETE.
Future<void> forgetOpenCodeSession(
  String conversationKey, {
  String? baseUrl,
  String? password,
  http.Client? client,
}) async {
  try {
    final OpenCodeSessionRegistry registry =
        await OpenCodeSessionRegistry.create();
    final OpenCodeSessionEntry? entry = await registry.find(conversationKey);
    if (entry == null || entry.sessionId.isEmpty) return;
    final String? base = baseUrl ?? OpenCodeServeClient.lastUsedBaseUrl;
    final String? pass = password ?? OpenCodeServeClient.lastUsedPassword;
    if (base != null && base.trim().isNotEmpty) {
      final http.Client deleter = client ?? http.Client();
      final bool ownsClient = client == null;
      try {
        await deleter
            .delete(
              Uri.parse(
                '${normalizeOpenCodeBase(base)}/api/session'
                '/${entry.sessionId}',
              ),
              headers: <String, String>{
                'authorization': openCodeBasicAuthHeader(pass ?? ''),
              },
            )
            .timeout(OpenCodeServeClient.requestTimeout);
      } catch (_) {
        // Swallowed by contract — the local forget below still runs.
      } finally {
        if (ownsClient) {
          try {
            deleter.close();
          } catch (_) {
            // Never let cleanup mask the forget.
          }
        }
      }
    }
    await registry.forget(conversationKey);
  } catch (_) {
    // Never throws by contract — deletion must not fail the chat purge.
  }
}

/// Client for an `opencode serve` v2 endpoint. See the library doc
/// comment above for the full design rationale; the flow inside
/// [complete] is:
///
/// 1. resolve the session — conversation-keyed turns reuse the
///    conversation's persistent session from [OpenCodeSessionRegistry]
///    (creating and saving it on the first turn, reconciling a changed
///    model best-effort, self-healing a 404 with a fresh session and
///    one prompt retry); null conversation keys create a throwaway
///    session;
/// 2. post the prompt — the LAST user message only for persistent
///    turns (its text parts as `text` plus `data:` images as `files`
///    entries; the `parts` array shape is never sent), the whole
///    flattened history for ephemeral ones;
/// 3. follow the live event stream for the answer (text deltas stream
///    into `onDelta`), falling back to the v1.55 long-poll wait/read
///    rounds whenever the stream proves unhealthy;
/// 4. extract the final answer (last completed assistant after our
///    prompt, text parts concatenated) or surface the run failure;
/// 5. clean up — the ephemeral session is deleted (always, from the
///    shared `finally`); the persistent session is left ALIVE.
///
/// v1.57.0 adds the execution-mode surface on the same machinery —
/// [ensureSession], [runTurn], [interruptSession] and [deleteSession];
/// see the library doc above for the division of labor (runTurn never
/// self-heals a 404 — the caller forgets, re-ensures and retries).
class OpenCodeServeClient extends LlmClient {
  // `client` must be forwarded to the super constructor AND mirrored into
  // `_injected` below — one parameter, two destinations, so it cannot be
  // a plain super parameter.
  // ignore: use_super_parameters
  OpenCodeServeClient({
    http.Client? client,
    bool offloadIsolate = true,
    OpenCodeControlMode Function()? modeReader,
  }) : _injected = client,
       // `offloadIsolate` cannot be an initializing formal: the parameter
       // stays publicly named while the field is private.
       // ignore: prefer_initializing_formals
       _offloadIsolate = offloadIsolate,
       // v1.65.0 — the control-mode getter, re-read at every session
       // create. Null (tests, side-call constructions) means the
       // fullControl default — the pre-v1.65.0 behavior.
       //
       // NOT an initializing formal on purpose: dart fix rewrites this
       // to `this._modeReader`, but a PRIVATE named parameter cannot be
       // passed from another library (di.dart, the tasks screen and the
       // tests all construct with modeReader:), so the public parameter
       // plus this explicit assignment — with the same lint ignore the
       // offloadIsolate line above carries — is the only shape that
       // keeps the seam callable.
       // ignore: prefer_initializing_formals
       _modeReader = modeReader,
       super(client: client);

  /// Mirrors the base class's private injected-transport field so this
  /// transport reuses the same test double across all of its requests.
  final http.Client? _injected;

  /// v1.65.0 — answers the control mode RIGHT NOW (see the library
  /// doc's "Control mode" section). Public so the task runner can
  /// refuse delegations while the provider is aiOnly; the same getter
  /// drives every session create.
  OpenCodeControlMode resolveControlMode() => _resolveMode();

  /// The control-mode getter injected at construction (null → the
  /// fullControl default).
  final OpenCodeControlMode Function()? _modeReader;

  /// The mode to create the NEXT session under: the reader's answer, or
  /// fullControl when none is wired.
  OpenCodeControlMode _resolveMode() =>
      _modeReader?.call() ?? OpenCodeControlMode.fullControl;

  /// v1.57.0 — when true (production) the JSON bodies are encoded inside
  /// `Isolate.run` exactly like the other transports; widget tests run
  /// inside a fake-async zone where spawned isolates never complete, so
  /// the harness passes false and keeps the encoding inline (the same
  /// seam `ChatStore`/`BackupService` expose for their off-UI-isolate
  /// work).
  final bool _offloadIsolate;

  /// The JSON encoding of a request body, off the UI isolate in
  /// production, inline under the widget-test harness.
  Future<String> _encodeBody(Map<String, dynamic> body) => _offloadIsolate
      ? Isolate.run(() => jsonEncode(body))
      : Future<String>.value(jsonEncode(body));

  /// Per-request timeout for the short endpoints (session create,
  /// prompt, model reconcile, message reads, interrupt, delete, info).
  /// Tests may shorten it to exercise the timeout translation quickly.
  static Duration requestTimeout = const Duration(seconds: 20);

  /// Timeout for the `/experimental/session/{id}/wait` long poll. The
  /// endpoint has NO server-side timeout, so the client must bound the
  /// wait itself — ten minutes covers the slowest tool runs. A stalled
  /// run is force-broken earlier through [LlmClient.forceCancel].
  static Duration waitTimeout = const Duration(minutes: 10);

  /// Test hook — how long the event-bus CONNECT may take before the
  /// turn falls back to the long-poll path.
  static Duration sseConnectTimeout = const Duration(seconds: 8);

  /// Test hook — grace after the stream opens before the fast-path
  /// probe reads the messages once: no `session.execution.started` in
  /// this window means the run most likely finished BEFORE the stream
  /// attached (the bus never replays past events).
  static Duration fastProbeDelay = const Duration(seconds: 3);

  /// Test hook — how long the stream may stay byte-silent mid-turn
  /// before the idle watchdog declares it dead and the long-poll path
  /// takes over. The server heartbeats every 15s, so a healthy stream
  /// never trips this.
  static Duration streamIdleTimeout = const Duration(minutes: 2);

  /// Test hook — the bounded tick of the stream-follow loop: the wait
  /// between events doubles as the shouldAbort poll cadence, so a
  /// silent stream stays abort-checkable without busy-spinning.
  static Duration abortPollInterval = const Duration(seconds: 2);

  /// Test hook — hard cap from prompt to completion for one turn, SSE
  /// and long-poll paths alike; exceeding it raises the retryable
  /// "request timeout." [LlmException].
  static Duration turnTimeout = const Duration(minutes: 10);

  /// Ambient endpoint memory for [forgetOpenCodeSession] (it is called
  /// from the delete-chat flow with only a conversation key, and the
  /// registry intentionally stores no server address): the base URL of
  /// the most recent [complete]/[probeVersion] request. Stale when the
  /// provider changed since — harmless, the DELETE then misses and is
  /// swallowed while the local binding is still forgotten.
  static String? lastUsedBaseUrl;

  /// Ambient endpoint memory — the password of the most recent
  /// [complete]/[probeVersion] request. See [lastUsedBaseUrl].
  static String? lastUsedPassword;

  /// Session registry for persistent turns — created lazily on the
  /// FIRST persistent call of this client instance (ONE registry per
  /// client; the di wiring hands the app exactly one client). Null
  /// while uncreated or when the prefs backend failed — the in-memory
  /// map below then carries the bindings for the rest of this process
  /// ("in-memory behavior"), silently.
  OpenCodeSessionRegistry? _registry;

  /// Whether [_registry] was already attempted (created or failed) —
  /// the prefs backend is not retried on every turn.
  bool _registryTried = false;

  /// Fallback binding store when the prefs-backed registry is unusable:
  /// same shape, this-process lifetime only.
  final Map<String, OpenCodeSessionEntry> _memorySessions =
      <String, OpenCodeSessionEntry>{};

  /// The HTTP client for one [complete] call: the injected test double
  /// when present, else a dedicated fresh client (closed in [complete]'s
  /// `finally` — matching the base transports' socket hygiene).
  http.Client _clientForCall() => _injected ?? http.Client();

  /// Runs one turn through the OpenCode Serve protocol. [tools] is
  /// intentionally ignored — the server-side agent runs its own tool
  /// loop, so our tool specs are never forwarded; the answer comes
  /// back as final text (see the class doc). The per-call client is
  /// registered under [cancelKey] so a stalled WAIT or a silent SSE
  /// stream is force-breakable like a stalled stream.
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
    lastUsedBaseUrl = base;
    lastUsedPassword = config.apiKey;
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
    lastUsedBaseUrl = base;
    lastUsedPassword = password;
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

  /// v1.57.0 — resolves the session an execution task prompts: a
  /// non-empty [conversationKey] with a remembered binding answers that
  /// id untouched (no create, no model reconcile — the runner owns the
  /// 404 heal) — UNLESS the binding was created under the OTHER control
  /// mode (v1.65.0): the remembered session then runs the wrong ruleset,
  /// so the binding is dropped and a FRESH session is created, saved
  /// under the key and answered. A miss creates a session carrying the
  /// config's provider/model pair and registers it under the key,
  /// exactly like [complete]'s first persistent turn; a null/blank key
  /// creates a THROWAWAY session that is never registered — the caller
  /// deletes it itself when done.
  Future<String> ensureSession({
    required LlmConfig config,
    String? conversationKey,
    http.Client? callClient,
  }) async {
    final String base = normalizeOpenCodeBase(config.baseUrl);
    lastUsedBaseUrl = base;
    lastUsedPassword = config.apiKey;
    final http.Client effective = callClient ?? _clientForCall();
    final bool ownsClient = callClient == null && _injected == null;
    try {
      final OpenCodeModelRef? modelRef = tryParseOpenCodeModelRef(config.model);
      final OpenCodeControlMode mode = _resolveMode();
      final String key = conversationKey ?? '';
      if (key.trim().isEmpty) {
        return await _createSession(
          effective,
          base: base,
          password: config.apiKey,
          modelRef: modelRef,
          titled: true,
        );
      }
      final OpenCodeSessionEntry? found = await _findRememberedSession(key);
      if (found != null && found.sessionId.isNotEmpty) {
        if (_matchesControlMode(found, mode)) {
          return found.sessionId;
        }
        // v1.65.0 — the remembered session was created under the OTHER
        // control mode's ruleset: forget the binding, create a fresh
        // session under the CURRENT mode (the old server-side session
        // is left to the server; it is never reused).
        await _forgetRememberedSession(key);
      }
      final String sessionId = await _createSession(
        effective,
        base: base,
        password: config.apiKey,
        modelRef: modelRef,
        titled: false,
      );
      await _rememberSession(
        key,
        _entryFor(sessionId, modelRef, controlMode: mode),
      );
      return sessionId;
    } finally {
      if (ownsClient) {
        try {
          effective.close();
        } catch (_) {
          // Never let cleanup mask the resolved session id.
        }
      }
    }
  }

  /// v1.57.0 — one execution turn against [sessionId], the session the
  /// caller owns (resolved through [ensureSession]): prompt [text] with
  /// the persistent body shape, run the SAME live-SSE answer flow
  /// [complete] uses — [onDelta] streams text live, [onToolActivity]
  /// streams tool activity live, an unhealthy stream hands over to the
  /// long-poll wait/read rounds — then read the final assistant message
  /// and answer its [OpenCodeTurnOutcome]: text, usage and the
  /// tool-activity trail (bus events plus any `tool` parts the message
  /// carries for tools the bus never reported, by name). A non-2xx
  /// (404 included) throws [LlmException] — the caller heals; abort
  /// semantics mirror [complete]. The session itself is never deleted
  /// here.
  Future<OpenCodeTurnOutcome> runTurn({
    required LlmConfig config,
    required String sessionId,
    required String text,
    void Function(String delta)? onDelta,
    OpenCodeToolTap? onToolActivity,
    bool Function()? shouldAbort,
    http.Client? callClient,
  }) async {
    if (shouldAbort?.call() ?? false) {
      throw const LlmAbortedException('');
    }
    final String base = normalizeOpenCodeBase(config.baseUrl);
    lastUsedBaseUrl = base;
    lastUsedPassword = config.apiKey;
    final http.Client effective = callClient ?? _clientForCall();
    final bool ownsClient = callClient == null && _injected == null;
    try {
      final String? promptMessageId = await _promptSession(
        effective,
        base: base,
        password: config.apiKey,
        sessionId: sessionId,
        body: <String, dynamic>{'text': text},
      );
      final _DeltaTap tap = _DeltaTap(onDelta);
      final _ToolTap toolTap = _ToolTap(onToolActivity);
      final _AnswerRead read = await _answerTurn(
        callClient: effective,
        base: base,
        password: config.apiKey,
        sessionId: sessionId,
        promptMessageId: promptMessageId,
        tap: tap,
        toolTap: toolTap,
        shouldAbort: shouldAbort,
      );
      return _outcomeOf(read, toolTap);
    } finally {
      if (ownsClient) {
        try {
          effective.close();
        } catch (_) {
          // Never let cleanup mask the turn's own outcome.
        }
      }
    }
  }

  /// v1.57.0 — interrupts whatever [sessionId] is currently running:
  /// `POST /api/session/{id}/interrupt`, the same request the abort
  /// path of [complete] makes. This is a plain call — no partial-answer
  /// recovery, never [LlmAbortedException]; a transport failure or
  /// non-2xx surfaces as [LlmException] for the caller to decide on.
  Future<void> interruptSession({
    required LlmConfig config,
    required String sessionId,
    http.Client? callClient,
  }) async {
    await _interruptOrDelete(config, callClient, (
      http.Client effective,
      String base,
    ) async {
      await _post(
        effective,
        Uri.parse('$base/api/session/$sessionId/interrupt'),
        base: base,
        password: config.apiKey,
      );
    });
  }

  /// v1.57.0 — deletes [sessionId] outright (`DELETE
  /// /api/session/{id}`), the runner's cleanup once a task is over.
  /// Same error contract as [interruptSession]: transport failures
  /// surface, [LlmAbortedException] never happens. The registry is NOT
  /// touched — forgetting a binding is [forgetOpenCodeSession]'s job.
  Future<void> deleteSession({
    required LlmConfig config,
    required String sessionId,
    http.Client? callClient,
  }) async {
    await _interruptOrDelete(config, callClient, (
      http.Client effective,
      String base,
    ) async {
      await _delete(
        effective,
        Uri.parse('$base/api/session/$sessionId'),
        base: base,
        password: config.apiKey,
      );
    });
  }

  /// Shared one-request plumbing for [interruptSession] and
  /// [deleteSession]: Basic auth on the request, a fresh throwaway
  /// client (bounded by the 20s [requestTimeout]) closed in the
  /// `finally` when [callClient] is null and none was injected, and
  /// transport errors surfaced — never swallowed, never
  /// [LlmAbortedException].
  Future<void> _interruptOrDelete(
    LlmConfig config,
    http.Client? callClient,
    Future<void> Function(http.Client, String) run,
  ) async {
    final String base = normalizeOpenCodeBase(config.baseUrl);
    lastUsedBaseUrl = base;
    lastUsedPassword = config.apiKey;
    final http.Client effective = callClient ?? _clientForCall();
    final bool ownsClient = callClient == null && _injected == null;
    try {
      await run(effective, base);
    } finally {
      if (ownsClient) {
        try {
          effective.close();
        } catch (_) {
          // Never let cleanup mask the surfaced transport error.
        }
      }
    }
  }

  /// Routes the turn by [LlmConfig.conversationKey]: persistent (the
  /// chat owns a server-side session that survives the turn) vs
  /// ephemeral (the v1.55 throwaway flow). Both funnel into the shared
  /// prompt → stream → read core ([_answerTurn]).
  Future<AssistantTurn> _runTurn({
    required http.Client callClient,
    required String base,
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
  }) async {
    final _DeltaTap tap = _DeltaTap(onDelta);
    final String? key = _persistentKeyOf(config);
    if (key == null) {
      return _ephemeralTurn(
        callClient: callClient,
        base: base,
        config: config,
        messages: messages,
        tap: tap,
        shouldAbort: shouldAbort,
      );
    }
    return _persistentTurn(
      callClient: callClient,
      base: base,
      config: config,
      messages: messages,
      tap: tap,
      shouldAbort: shouldAbort,
    );
  }

  /// The conversation key when [config] marks a persistent conversation;
  /// null for ephemeral side calls. A blank key degrades to ephemeral.
  String? _persistentKeyOf(LlmConfig config) {
    final String key = config.conversationKey?.trim() ?? '';
    return key.isEmpty ? null : config.conversationKey;
  }

  /// The persistent ([LlmConfig.conversationKey]) turn: resolve the
  /// conversation's server-side session through the registry (create on
  /// the first turn, model-reconcile on reuse, 404 self-heal), send ONLY
  /// the new user message, stream the answer — and leave the session
  /// ALIVE for the next turn (no delete: the server owns the context).
  Future<AssistantTurn> _persistentTurn({
    required http.Client callClient,
    required String base,
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    required _DeltaTap tap,
    required bool Function()? shouldAbort,
  }) async {
    final String password = config.apiKey;
    final OpenCodeModelRef? modelRef = tryParseOpenCodeModelRef(config.model);
    final String key = config.conversationKey!;
    final OpenCodeControlMode mode = _resolveMode();
    final OpenCodeSessionEntry? found = await _findRememberedSession(key);
    String sessionId;
    bool reused;
    if (found != null &&
        found.sessionId.isNotEmpty &&
        _matchesControlMode(found, mode)) {
      reused = true;
      sessionId = found.sessionId;
      await _reconcileSessionModel(
        callClient,
        base: base,
        password: password,
        key: key,
        entry: found,
        modelRef: modelRef,
      );
    } else {
      reused = false;
      if (found != null) {
        // v1.65.0 — the remembered session runs the OTHER control
        // mode's ruleset (the setting flipped since it was created):
        // drop the binding — the fresh session below replaces it. The
        // server keeps the old session; this transport never reuses it.
        await _forgetRememberedSession(key);
      }
      sessionId = await _createSession(
        callClient,
        base: base,
        password: password,
        modelRef: modelRef,
        titled: false,
      );
      await _rememberSession(
        key,
        _entryFor(sessionId, modelRef, controlMode: mode),
      );
    }
    if (_abortRequested(shouldAbort)) {
      await _abortRun(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        promptMessageId: null,
      );
    }
    final Map<String, dynamic> promptBody = _persistentPromptBody(messages);
    String? promptMessageId;
    try {
      promptMessageId = await _promptSession(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        body: promptBody,
      );
    } on LlmException catch (error) {
      if (!reused || error.statusCode != 404) rethrow;
      // 404 on a REUSED session: the server lost it (restart / wipe) —
      // forget the binding, create a fresh session, retry the prompt
      // ONCE. Never a general retry: a 404 on a brand-new session is
      // a genuine server problem and rethrows above.
      sessionId = await _healMissingSession(
        callClient,
        base: base,
        password: password,
        key: key,
        modelRef: modelRef,
      );
      promptMessageId = await _promptSession(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        body: promptBody,
      );
    }
    final _AnswerRead read = await _answerTurn(
      callClient: callClient,
      base: base,
      password: password,
      sessionId: sessionId,
      promptMessageId: promptMessageId,
      tap: tap,
      shouldAbort: shouldAbort,
    );
    return read.turn;
  }

  /// The ephemeral (null conversation key) turn: throwaway session, the
  /// whole history flattened into ONE prompt (v1.55 semantics), and the
  /// session deleted best-effort from the `finally` on every exit —
  /// success, failure and abort alike.
  Future<AssistantTurn> _ephemeralTurn({
    required http.Client callClient,
    required String base,
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    required _DeltaTap tap,
    required bool Function()? shouldAbort,
  }) async {
    final String password = config.apiKey;
    final OpenCodeModelRef? modelRef = tryParseOpenCodeModelRef(config.model);
    final String sessionId = await _createSession(
      callClient,
      base: base,
      password: password,
      modelRef: modelRef,
      titled: true,
    );
    try {
      if (_abortRequested(shouldAbort)) {
        await _abortRun(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
          promptMessageId: null,
        );
      }
      final String? promptMessageId = await _promptSession(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        body: <String, dynamic>{'text': flattenOpenCodePrompt(messages)},
      );
      final _AnswerRead read = await _answerTurn(
        callClient: callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        promptMessageId: promptMessageId,
        tap: tap,
        shouldAbort: shouldAbort,
      );
      return read.turn;
    } finally {
      await _deleteSessionBestEffort(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
      );
    }
  }

  /// The post-prompt core both paths share: follow the live event
  /// stream (text deltas streamed into the chat UI, terminal event ends
  /// the run), fall back to the long-poll rounds when the stream proves
  /// unhealthy, then read the session and extract the final answer
  /// with the v1.55 recipe. [tap] applies the v1.56 delta rule — a turn
  /// that streamed live never re-emits its whole text at the end. A
  /// [toolTap] (execution turns only) additionally collects the bus's
  /// `session.tool.*` events for the turn's tool-activity trail; chat
  /// turns pass none and those events stay bookkeeping.
  Future<_AnswerRead> _answerTurn({
    required http.Client callClient,
    required String base,
    required String password,
    required String sessionId,
    required String? promptMessageId,
    required _DeltaTap tap,
    _ToolTap? toolTap,
    required bool Function()? shouldAbort,
  }) async {
    if (_abortRequested(shouldAbort)) {
      await _abortRun(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        promptMessageId: promptMessageId,
      );
    }
    final DateTime deadline = DateTime.now().add(turnTimeout);
    final _SseOutcome outcome = await _followEventStream(
      callClient: callClient,
      base: base,
      password: password,
      sessionId: sessionId,
      tap: tap,
      toolTap: toolTap,
      shouldAbort: shouldAbort,
      fastProbe: () => _probeForEarlyAnswer(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        promptMessageId: promptMessageId,
      ),
      deadline: deadline,
    );
    final _AnswerRead? early = outcome.earlyAnswer;
    if (early != null) {
      return _AnswerRead(tap.finish(early.turn), early.message);
    }
    if (outcome.end == _SseEnd.aborted) {
      await _abortRun(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
        promptMessageId: promptMessageId,
      );
    }
    return _waitReadAnswer(
      callClient: callClient,
      base: base,
      password: password,
      sessionId: sessionId,
      promptMessageId: promptMessageId,
      tap: tap,
      shouldAbort: shouldAbort,
      deadline: deadline,
      terminalSeen: outcome.end == _SseEnd.completed,
      streamFailure: outcome.failure,
    );
  }

  /// Completion read for both SSE endings: [terminalSeen] (a terminal
  /// event arrived — the run is over, ONE read settles it) or the
  /// long-poll fallback (the v1.55 bounded wait/read rounds, including
  /// the ~5ms flip-race safety net). [streamFailure] is the
  /// `execution.failed` error message — it only surfaces when the final
  /// answer is empty (a failed run that still produced text answers
  /// with that text).
  Future<_AnswerRead> _waitReadAnswer({
    required http.Client callClient,
    required String base,
    required String password,
    required String sessionId,
    required String? promptMessageId,
    required _DeltaTap tap,
    required bool Function()? shouldAbort,
    required DateTime deadline,
    required bool terminalSeen,
    required String? streamFailure,
  }) async {
    List<Map<String, dynamic>> history = const <Map<String, dynamic>>[];
    int answerIndex = -1;
    if (terminalSeen) {
      if (_abortRequested(shouldAbort)) {
        await _abortRun(
          callClient,
          base: base,
          password: password,
          sessionId: sessionId,
          promptMessageId: promptMessageId,
        );
      }
      history = await _readMessages(
        callClient,
        base: base,
        password: password,
        sessionId: sessionId,
      );
      answerIndex = _answerIndexAfter(
        history,
        _indexOfMessageId(history, promptMessageId),
      );
    } else {
      for (int round = 0; round < _maxWaitRounds; round++) {
        if (DateTime.now().isAfter(deadline)) {
          throw LlmException('OpenCode Serve: request timeout.');
        }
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
            promptMessageId: promptMessageId,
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
            promptMessageId: promptMessageId,
          );
        }
        final int promptIndex = _indexOfMessageId(history, promptMessageId);
        answerIndex = _answerIndexAfter(history, promptIndex);
        // The idle marker is appended when the run ENDS. If it is there
        // without an answer, waiting again cannot produce more
        // messages — extract and let the failure mapping speak.
        if (answerIndex >= 0 || _idleAfter(history, promptIndex)) break;
      }
    }
    // Final answer: the LAST assistant message after our prompt with
    // `time.completed` set, its text parts concatenated.
    if (answerIndex >= 0) {
      final Map<String, dynamic> answer = history[answerIndex];
      final String text = _assistantText(answer);
      if (text.trim().isNotEmpty) {
        return _AnswerRead(
          tap.finish(AssistantTurn(content: text, usage: _tokensOf(answer))),
          answer,
        );
      }
    }
    final String? failure = streamFailure ?? _failedIdleMessage(history);
    if (failure != null) {
      throw LlmException('OpenCode Serve: $failure');
    }
    throw LlmException('OpenCode Serve: the agent produced no text answer.');
  }

  /// The fast-path probe: ONE message read after the stream opened but
  /// no `session.execution.started` arrived — an answer that completed
  /// BEFORE the stream attached (the bus does not replay past events)
  /// would otherwise wait out the full stream. Null = nothing settled
  /// yet; the stream keeps following.
  Future<_AnswerRead?> _probeForEarlyAnswer(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
    required String? promptMessageId,
  }) async {
    final List<Map<String, dynamic>> messages = await _readMessages(
      callClient,
      base: base,
      password: password,
      sessionId: sessionId,
    );
    final int answerIndex = _answerIndexAfter(
      messages,
      _indexOfMessageId(messages, promptMessageId),
    );
    if (answerIndex < 0) return null;
    final Map<String, dynamic> answer = messages[answerIndex];
    final String text = _assistantText(answer);
    if (text.trim().isEmpty) return null;
    return _AnswerRead(
      AssistantTurn(content: text, usage: _tokensOf(answer)),
      answer,
    );
  }

  // ── Registry plumbing ───────────────────────────────────────────────────

  /// The lazily created registry, or null once creation was attempted
  /// and failed (the in-memory map is the degraded store then).
  Future<OpenCodeSessionRegistry?> _sessionRegistry() async {
    final OpenCodeSessionRegistry? existing = _registry;
    if (existing != null) return existing;
    if (_registryTried) return null;
    _registryTried = true;
    try {
      return _registry = await OpenCodeSessionRegistry.create();
    } catch (_) {
      // Degraded to the in-memory map — silently, by design.
      return null;
    }
  }

  /// The remembered entry for [key]: the registry's row when present,
  /// else the in-memory fallback (covers a registry whose persist step
  /// failed after a save — this process still knows the binding).
  Future<OpenCodeSessionEntry?> _findRememberedSession(String key) async {
    final OpenCodeSessionRegistry? registry = await _sessionRegistry();
    if (registry != null) {
      final OpenCodeSessionEntry? entry = await registry.find(key);
      if (entry != null) return entry;
    }
    return _memorySessions[key];
  }

  /// Remembers [entry] under [key]: always in the in-memory map, plus
  /// the registry when usable. Persistence failures are swallowed by the
  /// registry itself; a rethrow here would kill an ongoing chat for a
  /// bookkeeping write.
  Future<void> _rememberSession(String key, OpenCodeSessionEntry entry) async {
    _memorySessions[key] = entry;
    final OpenCodeSessionRegistry? registry = await _sessionRegistry();
    if (registry == null) return;
    try {
      await registry.save(key, entry);
    } catch (_) {
      // The in-memory binding above still carries this run.
    }
  }

  /// Drops the remembered binding for [key] everywhere.
  Future<void> _forgetRememberedSession(String key) async {
    _memorySessions.remove(key);
    final OpenCodeSessionRegistry? registry = await _sessionRegistry();
    if (registry == null) return;
    try {
      await registry.forget(key);
    } catch (_) {
      // Swallow — the re-created binding overwrites it right after.
    }
  }

  /// The entry shape for [sessionId] with the model ref the transport
  /// just used (null pieces when the model was unparseable — the server
  /// default) and, since v1.65.0, the control mode the session was
  /// created under (a later flip detects the mismatch and re-binds).
  OpenCodeSessionEntry _entryFor(
    String sessionId,
    OpenCodeModelRef? ref, {
    OpenCodeControlMode? controlMode,
  }) => OpenCodeSessionEntry(
    sessionId: sessionId,
    providerId: ref?.providerID,
    modelId: ref?.id,
    controlMode: (controlMode ?? _resolveMode()).name,
  );

  /// v1.65.0 — true when [entry]'s remembered session was created under
  /// [mode]. A LEGACY entry (no controlMode recorded, pre-v1.65.0)
  /// matches fullControl: those sessions were created without any
  /// ruleset, which is the fullControl behavior. An unknown recorded
  /// name degrades to fullControl the same way.
  bool _matchesControlMode(
    OpenCodeSessionEntry entry,
    OpenCodeControlMode mode,
  ) =>
      (tryParseOpenCodeControlMode(entry.controlMode) ??
          OpenCodeControlMode.fullControl) ==
      mode;

  /// Refreshes a reused session's model when the preset's model changed
  /// since the binding was saved: best-effort
  /// `POST /api/session/{id}/model` (errors swallowed — the run itself
  /// decides what it can use) followed by a re-save of the new pair.
  /// Runs BEFORE prompting. A 404 here is swallowed too — the prompt
  /// right after will 404 as well and take the self-heal path.
  Future<void> _reconcileSessionModel(
    http.Client callClient, {
    required String base,
    required String password,
    required String key,
    required OpenCodeSessionEntry entry,
    required OpenCodeModelRef? modelRef,
  }) async {
    if (modelRef == null) return; // Nothing parseable to reconcile to.
    if (entry.providerId == modelRef.providerID &&
        entry.modelId == modelRef.id) {
      return; // The remembered model already matches the preset.
    }
    try {
      await _post(
        callClient,
        Uri.parse('$base/api/session/${entry.sessionId}/model'),
        body: await _encodeBody(<String, dynamic>{'model': modelRef.toJson()}),
        base: base,
        password: password,
      );
      await _rememberSession(key, _entryFor(entry.sessionId, modelRef));
    } catch (_) {
      // Best-effort by design — see the doc above.
    }
  }

  /// The 404 self-heal: forget the dead binding, create a FRESH
  /// session, save it under the same conversation key, answer its id.
  /// The fresh session carries the CURRENT control mode (v1.65.0) —
  /// the old one died with the server anyway.
  Future<String> _healMissingSession(
    http.Client callClient, {
    required String base,
    required String password,
    required String key,
    required OpenCodeModelRef? modelRef,
  }) async {
    await _forgetRememberedSession(key);
    final String fresh = await _createSession(
      callClient,
      base: base,
      password: password,
      modelRef: modelRef,
      titled: false,
    );
    await _rememberSession(
      key,
      _entryFor(fresh, modelRef, controlMode: _resolveMode()),
    );
    return fresh;
  }

  // ── Prompt bodies ───────────────────────────────────────────────────────

  /// Builds the persistent-session prompt body from [messages]: ONLY
  /// the last user message travels (the server already holds every
  /// earlier turn) — its text parts joined as `text`, its `image_url`
  /// parts as `files` entries `{'uri': <data: URI>}`. Remote image URLs
  /// are dropped: the prompt API takes inline data, not URLs ZAgents
  /// would have to download itself. Missing/empty last user message →
  /// the flattened history fallback (defensive — an empty prompt turn
  /// would be a wasted server run).
  Map<String, dynamic> _persistentPromptBody(
    List<Map<String, dynamic>> messages,
  ) {
    Map<String, dynamic>? lastUser;
    for (final Map<String, dynamic> message in messages) {
      final String role = (message['role']?.toString() ?? '')
          .trim()
          .toLowerCase();
      if (role == 'user') lastUser = message;
    }
    if (lastUser == null) {
      return <String, dynamic>{'text': flattenOpenCodePrompt(messages)};
    }
    final _UserContent content = _readUserContent(lastUser['content']);
    if (content.text.trim().isEmpty && content.files.isEmpty) {
      return <String, dynamic>{'text': flattenOpenCodePrompt(messages)};
    }
    return <String, dynamic>{
      'text': content.text,
      if (content.files.isNotEmpty) 'files': content.files,
    };
  }

  // ── HTTP protocol steps ──────────────────────────────────────────────────

  /// Creates a session. [modelRef] null (empty or unparseable model)
  /// means the body omits `model` and the server picks its default;
  /// [titled] false (persistent) omits the title so the server
  /// generates one from the first message, official-client style.
  /// Model refs are NOT validated at create time by the server — a
  /// bogus ref only fails later, at the run.
  ///
  /// v1.65.0 — the body also carries the control-mode ruleset in BOTH
  /// wire shapes ([openCodeSessionControlBody]); a server that knows
  /// neither shape ignores them both and keeps its defaults.
  Future<String> _createSession(
    http.Client callClient, {
    required String base,
    required String password,
    OpenCodeModelRef? modelRef,
    required bool titled,
  }) async {
    final Map<String, dynamic> body = <String, dynamic>{
      if (titled) 'title': kOpenCodeSessionTitle,
      if (modelRef != null) 'model': modelRef.toJson(),
      ...openCodeSessionControlBody(_resolveMode()),
    };
    final http.Response response = await _post(
      callClient,
      Uri.parse('$base/api/session'),
      body: await _encodeBody(body),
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

  /// Posts the prompt [body] (flat `text` + optional `files` — the
  /// v1-style `parts` array is never sent); answers the created user
  /// message's id (null when the envelope is unusable — the answer
  /// lookup then tolerates the whole list instead).
  Future<String?> _promptSession(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
    required Map<String, dynamic> body,
  }) async {
    final http.Response response = await _post(
      callClient,
      Uri.parse('$base/api/session/$sessionId/prompt'),
      body: await _encodeBody(body),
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
    // probe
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

  /// The abort path: interrupt the run, read the messages one last
  /// time and keep whatever partial assistant text exists after OUR
  /// prompt (may be ''). The ephemeral session delete still runs from
  /// `_ephemeralTurn`'s `finally`; a persistent session is kept.
  /// Always throws [LlmAbortedException] — the caller never continues.
  Future<Never> _abortRun(
    http.Client callClient, {
    required String base,
    required String password,
    required String sessionId,
    required String? promptMessageId,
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
      partial = _lastAssistantAfter(
        messages,
        _indexOfMessageId(messages, promptMessageId),
      );
    } catch (_) {
      // Best-effort partial recovery — '' is a legitimate partial.
    }
    throw LlmAbortedException(partial);
  }

  // ── Live event stream (SSE) ─────────────────────────────────────────────

  /// Opens the event bus for [sessionId] and follows it to a verdict:
  /// terminal (read now), unhealthy (long-poll fallback), or aborted.
  /// Stream-own failures NEVER throw — they hand the turn over; only
  /// the overall turn deadline does. The subscription is ALWAYS
  /// cancelled before returning (abort included).
  Future<_SseOutcome> _followEventStream({
    required http.Client callClient,
    required String base,
    required String password,
    required String sessionId,
    required _DeltaTap tap,
    _ToolTap? toolTap,
    required bool Function()? shouldAbort,
    required Future<_AnswerRead?> Function() fastProbe,
    required DateTime deadline,
  }) async {
    http.StreamedResponse response;
    try {
      final http.Request request = http.Request('GET', _eventUri(base))
        ..headers['authorization'] = openCodeBasicAuthHeader(password)
        ..headers['accept'] = 'text/event-stream';
      response = await callClient
          .send(request)
          .timeout(OpenCodeServeClient.sseConnectTimeout);
    } catch (_) {
      // Connect error or timeout — the long-poll path takes over.
      return const _SseOutcome(_SseEnd.fallback);
    }
    if (response.statusCode != 200) {
      try {
        await response.stream.drain<void>();
      } catch (_) {
        // Draining must not mask the fallback verdict.
      }
      return const _SseOutcome(_SseEnd.fallback);
    }
    final _EventStreamFollower follower = _EventStreamFollower(
      sessionId: sessionId,
      tap: tap,
      toolTap: toolTap,
    );
    final StreamSubscription<List<int>> subscription = response.stream.listen(
      follower.onChunk,
      onDone: follower.onDone,
      onError: follower.onError,
      cancelOnError: true,
    );
    try {
      final _SseOutcome outcome = await follower.run(
        shouldAbort: shouldAbort,
        fastProbe: fastProbe,
        deadline: deadline,
      );
      return outcome;
    } finally {
      // v1.57.0 — best-effort release: the cancel future must NEVER gate
      // the turn's answer read. A stream controller that delivers its
      // done event lazily (as observed under the widget tests' fake
      // async zone, where it never lands at all) would otherwise stall
      // the turn forever — production's real event loop hides the trap.
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
  }

  /// The event-bus URL: repeated `types` query parameters (the server
  /// takes them REPEATED — a comma-joined list is invalid on this
  /// endpoint).
  Uri _eventUri(String base) => Uri.parse('$base/api/event').replace(
    queryParameters: <String, List<String>>{'types': kOpenCodeEventTypes},
  );

  // ── Answer extraction (the v1.55 recipe) ────────────────────────────────

  /// The LAST assistant message after [promptIndex], completed or not —
  /// the abort partial; '' when none exists. A null prompt id makes
  /// this the whole list, the v1.55 behavior for unusable envelopes.
  String _lastAssistantAfter(
    List<Map<String, dynamic>> messages,
    int promptIndex,
  ) {
    for (int i = messages.length - 1; i > promptIndex; i--) {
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
  /// session only ever sees OUR run's marker, so this is unambiguous;
  /// on a persistent session the marker of the just-finished run is the
  /// only one that can appear after OUR prompt.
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

  /// v1.57.0 — assembles the execution outcome from the finished
  /// answer read and the turn's bus-reported tool activities, merging
  /// in the final assistant message's own `tool` parts for tools the
  /// bus never named — by tool NAME, so a tool the stream covered is
  /// never listed twice.
  OpenCodeTurnOutcome _outcomeOf(_AnswerRead read, _ToolTap toolTap) {
    final List<OpenCodeToolActivity> activities = <OpenCodeToolActivity>[
      ...toolTap.activities,
    ];
    final Set<String> busTools = toolTap.activities
        .map((OpenCodeToolActivity activity) => activity.tool)
        .toSet();
    final Map<String, dynamic>? message = read.message;
    if (message != null) {
      final List<OpenCodeToolActivity> mined = _toolActivitiesOfMessage(
        message,
      );
      for (final OpenCodeToolActivity activity in mined) {
        if (busTools.add(activity.tool)) activities.add(activity);
      }
    }
    return OpenCodeTurnOutcome(
      content: read.turn.content,
      usage: read.turn.usage,
      toolActivities: activities,
    );
  }

  /// v1.57.0 — tool activities mined from an assistant MESSAGE's `tool`
  /// content parts (the v2 shape: `name` plus `state.status`, with the
  /// output under `state.content` or the failure under `state.error`).
  /// This is the recovery path when the event bus never reported a
  /// tool — an unhealthy stream must not lose the tool trail. `state`
  /// maps onto the activity vocabulary: completed → success, error →
  /// failed, running/streaming → started; unknown statuses and nameless
  /// parts are skipped.
  List<OpenCodeToolActivity> _toolActivitiesOfMessage(
    Map<String, dynamic> message,
  ) {
    final Object? content = message['content'];
    if (content is! List) return const <OpenCodeToolActivity>[];
    final List<OpenCodeToolActivity> activities = <OpenCodeToolActivity>[];
    for (final Object? part in content) {
      if (part is! Map<String, dynamic>) continue;
      if (part['type']?.toString() != 'tool') continue;
      final String name = part['name']?.toString() ?? '';
      if (name.isEmpty) continue;
      final Map<String, dynamic>? state = asJsonMap(part['state']);
      final String status = state?['status']?.toString() ?? '';
      if (status == 'completed') {
        activities.add(
          OpenCodeToolActivity(
            tool: name,
            state: 'success',
            detail: _firstToolTextPart(state?['content']),
          ),
        );
      } else if (status == 'error') {
        activities.add(
          OpenCodeToolActivity(
            tool: name,
            state: 'failed',
            detail: asJsonMap(state?['error'])?['message']?.toString(),
          ),
        );
      } else if (status == 'running' || status == 'streaming') {
        activities.add(OpenCodeToolActivity(tool: name, state: 'started'));
      }
    }
    return activities;
  }

  /// True when the caller asked for an abort at this moment.
  bool _abortRequested(bool Function()? shouldAbort) =>
      shouldAbort?.call() ?? false;

  // ── HTTP plumbing ───────────────────────────────────────────────────────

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

/// How following the event stream for one turn ended.
enum _SseEnd {
  /// A terminal event arrived (succeeded / failed / interrupted) — the
  /// run is over; read the messages once.
  completed,

  /// The stream proved unhealthy (connect failure, non-200, ended or
  /// erroring mid-turn, silent past the idle watchdog) — the long-poll
  /// core takes over.
  fallback,

  /// `shouldAbort` turned true mid-stream — interrupt, partial read,
  /// [LlmAbortedException].
  aborted,
}

/// One turn's answer read: the finished [AssistantTurn] plus the final
/// assistant MESSAGE it was extracted from, when a message list
/// produced it. complete() consumes only the turn; the execution API
/// additionally mines the message for its tool parts. Library-private
/// by design.
class _AnswerRead {
  const _AnswerRead(this.turn, [this.message]);

  /// The turn's final answer.
  final AssistantTurn turn;

  /// The assistant message [turn] was extracted from, when known.
  final Map<String, dynamic>? message;
}

/// One event-stream follow's result: the [end] verdict plus the
/// payloads individual endings carry.
class _SseOutcome {
  const _SseOutcome(this.end, {this.failure, this.earlyAnswer});

  /// How the follow ended.
  final _SseEnd end;

  /// `session.execution.failed`'s `data.error.message` — surfaces only
  /// when the final read finds no text answer (a failed run that still
  /// produced text answers with that text).
  final String? failure;

  /// Fast-path probe hit: the run completed before the stream attached,
  /// so the probe's answer read ships without another read.
  final _AnswerRead? earlyAnswer;
}

/// Live-delta tap for one turn: forwards [session.text.delta] text into
/// the caller's `onDelta` while remembering whether ANYTHING streamed
/// live. That flag drives the v1.56 re-emission rule: a turn that
/// streamed live deltas must not re-emit its whole final text at the
/// end (the chat UI already rendered it live and the final turn
/// replaces it); a turn that fell back to the long-poll path emits the
/// finished text as ONE delta — the v1.55 behavior, kept so
/// non-streaming callers still see the answer as a delta.
class _DeltaTap {
  _DeltaTap(this._onDelta);

  final void Function(String delta)? _onDelta;

  /// Whether any live delta was forwarded.
  bool _streamed = false;

  /// Streams one live delta through (if the caller listens at all).
  void call(String delta) {
    _streamed = true;
    _onDelta?.call(delta);
  }

  /// Emits [text] as the single finished delta — only when nothing
  /// streamed live beforehand.
  void emitFinalOnce(String text) {
    if (!_streamed) _onDelta?.call(text);
  }

  /// Finishes [turn]: the final-delta rule applied, then the turn.
  AssistantTurn finish(AssistantTurn turn) {
    emitFinalOnce(turn.content);
    return turn;
  }
}

/// Tool-activity tap for one turn: records every `session.tool.*`
/// activity the event bus reports — forwarding each live into the
/// caller's callback when one listens — so the turn's outcome can
/// merge the bus trail with the message-mined one. Library-private by
/// design.
class _ToolTap {
  _ToolTap(this._onActivity);

  final OpenCodeToolTap? _onActivity;

  /// Every activity observed on the bus this turn, in arrival order —
  /// the raw material of [OpenCodeTurnOutcome.toolActivities].
  final List<OpenCodeToolActivity> activities = <OpenCodeToolActivity>[];

  /// Records [activity]: collected first, forwarded live second.
  void emit(OpenCodeToolActivity activity) {
    activities.add(activity);
    _onActivity?.call(activity);
  }
}

/// Live SSE consumer for one turn. The HTTP subscription (the producer)
/// feeds bytes into [onChunk]; [run] (the consumer) interprets parsed
/// envelopes between bounded ticks — every tick polls `shouldAbort`,
/// checks the fast-probe deadline, the idle watchdog and the overall
/// turn deadline, so even a byte-silent stream stays abortable and
/// bounded. Library-private by design.
class _EventStreamFollower {
  _EventStreamFollower({
    required this.sessionId,
    required this.tap,
    this.toolTap,
  });

  /// The session whose events this turn cares about — everything else
  /// on the bus is dropped (a `opencode serve` instance may serve other
  /// clients at the same time).
  final String sessionId;

  /// The turn's live-delta tap.
  final _DeltaTap tap;

  /// The turn's tool-activity tap — null on chat turns, where the
  /// `session.tool.*` events are bookkeeping only.
  final _ToolTap? toolTap;

  /// Tool NAME by tool-call `id`, learned from the matching
  /// `session.tool.input.started` event — the success/failed payloads
  /// carry no name of their own, so this map is the join the activity
  /// trail is built on (the call id is the join key across the whole
  /// tool event family and the message's tool part).
  final Map<String, String> _toolNames = <String, String>{};

  /// Undecoded bytes of the frame currently being received.
  final List<int> _pending = <int>[];

  /// Parsed envelopes waiting for interpretation.
  final List<Map<String, dynamic>> _events = <Map<String, dynamic>>[];

  /// Completed whenever bytes arrive, an envelope lands or the stream
  /// ends — the run loop's bounded wait wakes early.
  Completer<void> _signal = Completer<void>();

  /// True once the byte stream ended (done OR error) — without a
  /// terminal event that means the stream went unhealthy mid-turn.
  bool _closed = false;

  /// True when OUR session's `session.execution.started` was seen — it
  /// gates the fast-path probe (a run that finished before the stream
  /// attached never emits one).
  bool _runStarted = false;

  /// The fast-path probe already ran — it is strictly one-shot.
  bool _probed = false;

  /// Last moment ANY bytes arrived — resets the idle watchdog; the
  /// server's 15s heartbeats keep a healthy stream above water.
  DateTime _lastActivity = DateTime.now();

  /// Producer: one chunk of event-bus bytes. Splits complete frames out
  /// of the pending buffer and wakes the run loop.
  void onChunk(List<int> chunk) {
    _lastActivity = DateTime.now();
    _pending.addAll(chunk);
    _drainFrames();
    _ping();
  }

  /// Producer: the stream ended cleanly — "closed without terminal" is
  /// the unhealthy-stream verdict downstream.
  void onDone() {
    _closed = true;
    _ping();
  }

  /// Producer: the stream errored — same verdict as ending.
  void onError(Object error) {
    _closed = true;
    _ping();
  }

  void _ping() {
    if (!_signal.isCompleted) _signal.complete();
  }

  /// Splits the pending bytes into complete frames at `\n\n`
  /// boundaries and parses each. Splitting on BYTES (not decoded text)
  /// is UTF-8-safe: the separator is ASCII and multibyte sequences
  /// never contain a raw `\n` byte, so a delta split across chunks
  /// cannot be decoded half-way.
  void _drainFrames() {
    while (true) {
      int separator = -1;
      for (int i = 0; i + 1 < _pending.length; i++) {
        if (_pending[i] == 10 && _pending[i + 1] == 10) {
          separator = i;
          break;
        }
      }
      if (separator < 0) return;
      final List<int> frame = _pending.sublist(0, separator);
      _pending.removeRange(0, separator + 2);
      _parseFrame(utf8.decode(frame, allowMalformed: true));
    }
  }

  /// Parses one frame's `data:` lines into an envelope and queues it.
  /// `:`-prefixed heartbeat lines are skipped, as are `event:`/`id:`
  /// metadata lines (the event type rides inside the JSON payload).
  /// Multiple `data:` lines join with `\n` per the SSE shape before the
  /// JSON decode; an undecodable frame is dropped, never fatal.
  void _parseFrame(String frame) {
    final List<String> dataLines = <String>[];
    for (final String rawLine in frame.split('\n')) {
      final String line = rawLine.trimRight(); // Tolerate stray \r.
      if (line.isEmpty || line.startsWith(':')) continue;
      if (line.startsWith('data:')) {
        dataLines.add(line.substring('data:'.length).trimLeft());
      }
    }
    if (dataLines.isEmpty) return;
    final Map<String, dynamic>? envelope = asJsonMap(
      tryDecodeJson(dataLines.join('\n')),
    );
    if (envelope != null) _events.add(envelope);
  }

  /// The consumer loop. Iteration order is deliberate: interpret what
  /// landed first (a queued terminal beats a closed stream), then the
  /// closed/abort/deadline checks, then the one-shot probe, then the
  /// idle watchdog — and only then the bounded wait for more bytes.
  Future<_SseOutcome> run({
    required bool Function()? shouldAbort,
    required Future<_AnswerRead?> Function() fastProbe,
    required DateTime deadline,
  }) async {
    final Stopwatch opened = Stopwatch()..start();
    while (true) {
      while (_events.isNotEmpty) {
        final _SseOutcome? outcome = _interpret(_events.removeAt(0));
        if (outcome != null) return outcome;
      }
      if (_closed) {
        return const _SseOutcome(_SseEnd.fallback);
      }
      if (shouldAbort?.call() ?? false) {
        return const _SseOutcome(_SseEnd.aborted);
      }
      if (DateTime.now().isAfter(deadline)) {
        throw LlmException('OpenCode Serve: request timeout.');
      }
      if (!_probed &&
          !_runStarted &&
          opened.elapsed >= OpenCodeServeClient.fastProbeDelay) {
        _probed = true;
        final _AnswerRead? answer = await fastProbe();
        if (answer != null) {
          return _SseOutcome(_SseEnd.completed, earlyAnswer: answer);
        }
      }
      if (DateTime.now().difference(_lastActivity) >
          OpenCodeServeClient.streamIdleTimeout) {
        return const _SseOutcome(_SseEnd.fallback);
      }
      if (_signal.isCompleted) _signal = Completer<void>();
      await Future.any(<Future<void>>[
        _signal.future,
        Future<void>.delayed(OpenCodeServeClient.abortPollInterval),
      ]);
    }
  }

  /// The tool NAME a success/failed event belongs to: those payloads
  /// carry only the tool-call `id`, so the name comes from the
  /// remembered `session.tool.input.started` announcement. Null when
  /// this turn never saw the id announced — the activity is then left
  /// to the final message read instead (the bus never replays past
  /// events, so a late-attaching stream genuinely misses the start).
  String? _toolNameOfCall(Object? id) {
    final String key = id?.toString() ?? '';
    if (key.isEmpty) return null;
    return _toolNames[key];
  }

  /// Interprets one envelope: non-null = the loop's verdict, null =
  /// keep following. Routing is by `data.sessionID` (the bus carries
  /// every session's traffic; only ours matters), with the event type at
  /// the envelope top level and the payload (`delta`, `error`) under
  /// `data`.
  _SseOutcome? _interpret(Map<String, dynamic> envelope) {
    final String type = envelope['type']?.toString() ?? '';
    final Map<String, dynamic> data =
        asJsonMap(envelope['data']) ?? const <String, dynamic>{};
    // The bus always greets with server.connected first — it only proves
    // the stream is alive, never that our run started.
    if (type == 'server.connected') return null;
    if (data['sessionID']?.toString() != sessionId) return null;
    switch (type) {
      case 'session.execution.started':
        _runStarted = true;
        return null;
      case 'session.text.delta':
        {
          final String delta = data['delta']?.toString() ?? '';
          if (delta.isNotEmpty) tap(delta);
          return null;
        }
      case 'session.execution.succeeded':
      case 'session.execution.interrupted':
        return const _SseOutcome(_SseEnd.completed);
      case 'session.execution.failed':
        {
          final String? message = asJsonMap(
            data['error'],
          )?['message']?.toString();
          return _SseOutcome(
            _SseEnd.completed,
            failure: (message == null || message.isEmpty)
                ? 'the run failed.'
                : message,
          );
        }
      case 'session.reasoning.delta':
        // Deliberately dropped: the chat UI has no separate reasoning
        // surface yet (v1.56), and mixing thinking into the answer text
        // would corrupt the final message. Revisit when a reasoning pane
        // lands — the event type is already subscribed above.
        return null;
      case 'session.tool.input.started':
        {
          final String name = data['name']?.toString() ?? '';
          if (name.isEmpty) return null;
          final String id = data['id']?.toString() ?? '';
          if (id.isNotEmpty) _toolNames[id] = name;
          toolTap?.emit(
            OpenCodeToolActivity(
              tool: name,
              state: 'started',
              at: DateTime.now(),
            ),
          );
          return null;
        }
      case 'session.tool.success':
        {
          final String? name = _toolNameOfCall(data['id']);
          if (name == null) return null;
          toolTap?.emit(
            OpenCodeToolActivity(
              tool: name,
              state: 'success',
              detail: _firstToolTextPart(data['content']),
              at: DateTime.now(),
            ),
          );
          return null;
        }
      case 'session.tool.failed':
        {
          final String? name = _toolNameOfCall(data['id']);
          if (name == null) return null;
          toolTap?.emit(
            OpenCodeToolActivity(
              tool: name,
              state: 'failed',
              detail: asJsonMap(data['error'])?['message']?.toString(),
              at: DateTime.now(),
            ),
          );
          return null;
        }
      case 'session.status':
        // Retry chatter (status.type 'retry') is informational only.
        return null;
      default:
        // text.started/ended, usage.updated and any future types are
        // bookkeeping; the message read stays the source of truth.
        return null;
    }
  }
}

/// Extracted pieces of one user message's content for the persistent
/// prompt: the joined text parts plus data: image attachments.
class _UserContent {
  const _UserContent(this.text, this.files);

  /// The message's text parts, joined.
  final String text;

  /// `{'uri': <data: URI>}` entries for every inline image part.
  final List<Map<String, dynamic>> files;
}

/// Reads one user `content` (String or OpenAI-style parts list): text
/// parts (and bare strings) join into [text]; `image_url` parts with a
/// `data:` URI (map-shaped `image_url` or a bare string) become
/// `{'uri': …}` files entries. Remote image URLs are skipped — the
/// prompt API takes inline data, not URLs the app would need to
/// download first. Defensive about shapes: anything unreadable
/// stringifies instead of throwing.
_UserContent _readUserContent(Object? content) {
  if (content is String) {
    return _UserContent(content, const <Map<String, dynamic>>[]);
  }
  if (content is List) {
    final StringBuffer text = StringBuffer();
    final List<Map<String, dynamic>> files = <Map<String, dynamic>>[];
    for (final Object? part in content) {
      if (part is Map<String, dynamic>) {
        final Object? type = part['type'];
        if (type == 'text' || (type == null && part['text'] != null)) {
          final Object? textPart = part['text'];
          if (textPart != null) text.write(textPart.toString());
        } else if (type == 'image_url') {
          final Object? image = part['image_url'];
          String? url;
          if (image is Map<String, dynamic>) {
            url = image['url']?.toString();
          } else if (image is String) {
            url = image;
          }
          if (url != null && url.startsWith('data:')) {
            files.add(<String, dynamic>{'uri': url});
          }
        }
      } else if (part is String) {
        text.write(part);
      }
    }
    return _UserContent(text.toString(), files);
  }
  return _UserContent(
    content?.toString() ?? '',
    const <Map<String, dynamic>>[],
  );
}
