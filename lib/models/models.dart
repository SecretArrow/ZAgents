import 'package:uuid/uuid.dart';

import '../l10n/app_strings.dart' show defaultLanguageCode;
import 'user_agent.dart' show UaMode, uaModeFromName;

/// Role of a chat message (OpenAI-compatible subset).
enum Role { system, user, assistant, tool }

/// Execution status of a tool call, for UI display.
enum ToolStatus { pending, running, success, error }

const Uuid _uuid = Uuid();

String newId() => _uuid.v4();

/// A single tool invocation requested by the model (or replayed from history).
class ToolCall {
  ToolCall({
    required this.id,
    required this.name,
    Map<String, dynamic>? arguments,
    this.status = ToolStatus.pending,
    this.resultText,
    this.screenshotPath,
  }) : arguments = arguments ?? const <String, dynamic>{};

  final String id;
  final String name;
  final Map<String, dynamic> arguments;
  ToolStatus status;
  String? resultText;
  String? screenshotPath;

  /// Short human-readable summary of the arguments for the UI.
  String get argsSummary {
    switch (name) {
      case 'browser_navigate':
        return arguments['url']?.toString() ?? '';
      case 'browser_click':
        return (arguments['text'] ?? arguments['selector'])?.toString() ?? '';
      case 'browser_type':
        // SECRETS (v1.41.0): a typed value may be a password, an OTP or a
        // seed phrase entered into a form. The transcript is persisted and
        // exported, so the content is never rendered — only its length.
        final String typed = arguments['text']?.toString() ?? '';
        return typed.isEmpty ? '' : '•••• (${typed.length} chars)';
      case 'browser_scroll':
        return '${arguments['direction'] ?? 'down'} ${arguments['amount'] ?? ''}'
            .trim();
      case 'browser_extract_text':
        // Language-neutral: UI adds a localized label when this is empty.
        return arguments['selector']?.toString() ?? '';
      case 'run_js':
        return arguments['code']?.toString() ?? '';
      case 'read_file':
      case 'write_file':
        return arguments['path']?.toString() ?? '';
      case 'node_run':
        final String code = arguments['code']?.toString() ?? '';
        return code.length > 40 ? '${code.substring(0, 40)}…' : code;
      case 'node_install':
      case 'node_remove':
        return arguments['package']?.toString() ?? '';
      case 'skill_install':
        return arguments['source']?.toString() ?? '';
      case 'skill_info':
        final String path = arguments['path']?.toString() ?? '';
        final String skill = arguments['name']?.toString() ?? '';
        return path.isEmpty ? skill : '$skill/$path';
      case 'skill_run':
        return '${arguments['name'] ?? ''} · '
                '${arguments['script'] ?? ''}'
            .trim();
      case 'skill_config':
        // SECRETS: the values object is never shown, persisted or sent
        // back to the provider — only the skill name is.
        return arguments['name']?.toString() ?? '';
      case 'request_confirmation':
        return arguments['title']?.toString() ?? '';
      default:
        final List<String> parts = <String>[];
        for (final MapEntry<String, dynamic> entry in arguments.entries) {
          if (parts.length == 3) break;
          final bool secret = _isSecretKey(entry.key);
          parts.add('${entry.key}: ${secret ? '<redacted>' : entry.value}');
        }
        return parts.join(', ');
    }
  }

  /// Argument keys whose VALUE is a credential. Compared lower-case with
  /// every non-alphanumeric character stripped, so `api_key`, `apiKey`
  /// and `API-KEY` all match.
  static const Set<String> _secretKeys = <String>{
    'token',
    'accesstoken',
    'refreshtoken',
    'idtoken',
    'password',
    'passwd',
    'passphrase',
    'pin',
    'secret',
    'clientsecret',
    'apikey',
    'privatekey',
    'seed',
    'seedphrase',
    'mnemonic',
    'authorization',
    'cookie',
    'credentials',
  };

  static bool _isSecretKey(String key) {
    final String normalized = key.toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9]'),
      '',
    );
    return _secretKeys.contains(normalized) ||
        normalized.endsWith('token') ||
        normalized.endsWith('password') ||
        normalized.endsWith('secret') ||
        normalized.endsWith('apikey') ||
        normalized.endsWith('privatekey');
  }

  /// Deep copy of [value] with credential values replaced by
  /// `<redacted>`. Depth-bounded: arguments are model-authored JSON and a
  /// pathological nesting must not blow the stack.
  static Object? _redactedValue(Object? value, [int depth = 0]) {
    if (depth > 8) return '<redacted>';
    if (value is Map) {
      return <String, dynamic>{
        for (final MapEntry<Object?, Object?> entry in value.entries)
          entry.key.toString(): _isSecretKey(entry.key.toString())
              ? '<redacted>'
              : _redactedValue(entry.value, depth + 1),
      };
    }
    if (value is List) {
      return <Object?>[
        for (final Object? item in value) _redactedValue(item, depth + 1),
      ];
    }
    return value;
  }

  /// Arguments that are safe to persist and to replay to the model.
  ///
  /// `skill_config` carries user secrets (API keys, wallet settings). They
  /// are written to the on-device skill config and MUST NOT be echoed into
  /// the transcript, the session export or the provider request — so only
  /// the skill name and the KEY names survive. Every other tool goes
  /// through the same redaction for credential-looking keys
  /// (`token`, `password`, `api_key`, `private_key`, …), because a tool
  /// argument is persisted verbatim in the chat file and the export.
  Map<String, dynamic> get safeArguments {
    if (name == 'skill_config') {
      final Object? rawValues = arguments['values'];
      final Iterable<Object?> keys = rawValues is Map
          ? rawValues.keys
          : const <Object?>[];
      return <String, dynamic>{
        'name': arguments['name'],
        'values': <String, dynamic>{
          for (final Object? key in keys) key.toString(): '<redacted>',
        },
      };
    }
    final Object? redacted = _redactedValue(arguments);
    final Map<String, dynamic> safe = redacted is Map<String, dynamic>
        ? redacted
        : <String, dynamic>{'value': redacted};
    // `browser_type`'s payload key is a generic `text`, but the value can
    // be a password or seed phrase typed into a form.
    if (name == 'browser_type' &&
        (arguments['text']?.toString().isNotEmpty ?? false)) {
      safe['text'] = '<redacted>';
    }
    return safe;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'arguments': safeArguments,
    'status': status.name,
    'resultText': resultText,
    'screenshotPath': screenshotPath,
  };

  factory ToolCall.fromJson(Map<String, dynamic> json) => ToolCall(
    id: json['id'] as String,
    name: json['name'] as String,
    arguments:
        (json['arguments'] as Map<String, dynamic>?) ??
        const <String, dynamic>{},
    status: ToolStatus.values.firstWhere(
      (s) => s.name == json['status'],
      orElse: () => ToolStatus.pending,
    ),
    resultText: json['resultText'] as String?,
    screenshotPath: json['screenshotPath'] as String?,
  );
}

/// Token usage reported by the provider for one assistant turn
/// (OpenAI-compatible `usage` object). Nullable everywhere: providers that
/// do not report usage simply leave it out, and statistics skip them.
class TokenUsage {
  const TokenUsage({
    required this.promptTokens,
    required this.completionTokens,
  });

  final int promptTokens;
  final int completionTokens;

  int get totalTokens => promptTokens + completionTokens;

  /// Parses the OpenAI-compatible `usage` object defensively; returns null
  /// when the shape is unusable (older exports, non-numeric values).
  static TokenUsage? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final int? prompt = (raw['prompt_tokens'] ?? raw['promptTokens']) is int
        ? (raw['prompt_tokens'] ?? raw['promptTokens']) as int
        : int.tryParse('${raw['prompt_tokens'] ?? raw['promptTokens']}');
    final int? completion =
        (raw['completion_tokens'] ?? raw['completionTokens']) is int
        ? (raw['completion_tokens'] ?? raw['completionTokens']) as int
        : int.tryParse(
            '${raw['completion_tokens'] ?? raw['completionTokens']}',
          );
    if (prompt == null || completion == null) return null;
    return TokenUsage(promptTokens: prompt, completionTokens: completion);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'prompt_tokens': promptTokens,
    'completion_tokens': completionTokens,
  };
}

/// A chat message, used both for UI display and (re)building the LLM wire
/// format.
class ChatMessage {
  ChatMessage({
    required this.id,
    required this.role,
    required this.content,
    this.toolCalls = const <ToolCall>[],
    this.toolCallId,
    this.toolName,
    required this.createdAt,
    this.isStreaming = false,
    this.attachments = const <ChatAttachment>[],
    this.model,
    this.usage,
    this.moduleName,
  });

  final String id;
  final Role role;
  final String content;

  /// Tool calls attached to an assistant message.
  final List<ToolCall> toolCalls;

  /// For [Role.tool] messages reconstructed from history (not shown in UI).
  final String? toolCallId;
  final String? toolName;
  final DateTime createdAt;
  final bool isStreaming;

  /// Files the user attached to this message (images / text / binary).
  final List<ChatAttachment> attachments;

  /// Model id that produced this assistant turn (v1.17.0 statistics).
  final String? model;

  /// Token usage reported by the provider for this assistant turn.
  final TokenUsage? usage;

  /// When set, this message carries the output of a chat module
  /// (plugins) run — rendered with the module badge in the UI.
  final String? moduleName;

  factory ChatMessage.user(
    String content, {
    List<ChatAttachment> attachments = const <ChatAttachment>[],
  }) => ChatMessage(
    id: newId(),
    role: Role.user,
    content: content,
    createdAt: DateTime.now(),
    attachments: attachments,
  );

  factory ChatMessage.assistant(
    String content, {
    List<ToolCall> toolCalls = const <ToolCall>[],
    bool isStreaming = false,
    String? model,
    TokenUsage? usage,
    String? moduleName,
    String? id,
  }) => ChatMessage(
    // v1.38.0: callers updating a message in place (streaming deltas,
    // finalize, status notes) pass the PREVIOUS id so the UI's per-message
    // ValueKey stays stable — new ids on every delta used to tear down and
    // re-inflate the whole bubble subtree ~20x/second (frame drops and
    // Plan-panel state loss).
    id: id ?? newId(),
    role: Role.assistant,
    content: content,
    toolCalls: toolCalls,
    createdAt: DateTime.now(),
    isStreaming: isStreaming,
    model: model,
    usage: usage,
    moduleName: moduleName,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'role': role.name,
    'content': content,
    if (toolCalls.isNotEmpty)
      'toolCalls': toolCalls.map((t) => t.toJson()).toList(),
    if (attachments.isNotEmpty)
      'attachments': attachments.map((a) => a.toJson()).toList(),
    'createdAt': createdAt.toIso8601String(),
    if (model != null) 'model': model,
    if (usage != null) 'usage': usage!.toJson(),
    if (moduleName != null) 'moduleName': moduleName,
  };

  factory ChatMessage.fromJson(Map<String, dynamic> json) => ChatMessage(
    id: json['id'] as String? ?? newId(),
    role: Role.values.firstWhere(
      (r) => r.name == json['role'],
      orElse: () => Role.assistant,
    ),
    content: json['content'] as String? ?? '',
    toolCalls: ((json['toolCalls'] as List<dynamic>?) ?? const <dynamic>[])
        .whereType<Map<String, dynamic>>()
        .map(ToolCall.fromJson)
        .toList(),
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
    attachments: ((json['attachments'] as List<dynamic>?) ?? const <dynamic>[])
        .whereType<Map<String, dynamic>>()
        .map(ChatAttachment.fromJson)
        .toList(),
    model: json['model'] as String?,
    usage: TokenUsage.fromJson(json['usage']),
    moduleName: json['moduleName'] as String?,
  );
}

/// Execution status of one todo in the agent's task plan.
enum TodoStatus { pending, inProgress, completed, blocked }

/// Accepts the wire spelling (`in_progress`), the Dart spelling
/// (`inProgress`) and common model typos/synonyms for done (`completed`,
/// `done`, `complete`, `finished`, `selesai`); `blocked` spellings map to
/// [TodoStatus.blocked]; anything unknown degrades to [TodoStatus.pending].
TodoStatus todoStatusFromName(String? name) {
  switch (name) {
    case 'in_progress':
    case 'inProgress':
      return TodoStatus.inProgress;
    case 'completed':
    case 'complete':
    case 'finished':
    case 'selesai':
    case 'done':
      return TodoStatus.completed;
    case 'blocked':
    case 'block':
    case 'terblokir':
      return TodoStatus.blocked;
    default:
      return TodoStatus.pending;
  }
}

String todoStatusToWire(TodoStatus status) =>
    status == TodoStatus.inProgress ? 'in_progress' : status.name;

/// One step of the agent's task plan, written by the model through the
/// `todo_write` tool. The full list is re-sent on every update, so the
/// latest `todo_write` call always describes the current plan state.
class TodoItem {
  const TodoItem({
    required this.content,
    this.status = TodoStatus.pending,
    this.id = '',
    this.blockedReason = '',
    this.dependsOn = const <String>[],
  });

  /// Stable identity across plan rewrites: positional ('1', '2', ...)
  /// assigned by [parseTodoList] when the model did not send ids, so the
  /// UI, nudges and the coordinator can reference steps even when the
  /// model re-sends the whole list. Empty for hand-built items.
  final String id;
  final String content;
  final TodoStatus status;

  /// Why the step is [TodoStatus.blocked] — required by the todo_write
  /// contract when a step is blocked. Clamped to [maxBlockedReasonLength]
  /// by [parseTodoList]/[clampBlockedReason].
  final String blockedReason;

  /// Ids of todos this one depends on (max [maxTodoDependencies]). The
  /// agent must not start this step before they are completed.
  final List<String> dependsOn;

  TodoItem copyWith({
    String? content,
    TodoStatus? status,
    String? id,
    String? blockedReason,
    List<String>? dependsOn,
  }) => TodoItem(
    content: content ?? this.content,
    status: status ?? this.status,
    id: id ?? this.id,
    blockedReason: blockedReason ?? this.blockedReason,
    dependsOn: dependsOn ?? this.dependsOn,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'content': content,
    'status': todoStatusToWire(status),
    if (status == TodoStatus.blocked && blockedReason.isNotEmpty)
      'blocked_reason': blockedReason,
    if (dependsOn.isNotEmpty) 'depends_on': dependsOn,
  };

  factory TodoItem.fromJson(Map<String, dynamic> json) => TodoItem(
    id: json['id']?.toString() ?? '',
    content: json['content']?.toString() ?? '',
    status: todoStatusFromName(json['status']?.toString()),
    blockedReason: clampBlockedReason(json['blocked_reason']?.toString()),
    dependsOn: clampTodoDependencies(
      (json['depends_on'] as List<dynamic>? ??
              json['dependsOn'] as List<dynamic>?)
          ?.map((Object? e) => e.toString())
          .toList(),
    ),
  );
}

/// Wire/storage cap for a todo's blocked reason (model verbosity guard).
const int maxBlockedReasonLength = 200;

/// Cap for how many dependencies a single todo may declare.
const int maxTodoDependencies = 10;

/// Trims [raw] and clamps it to [maxBlockedReasonLength] characters.
String clampBlockedReason(String? raw) {
  final String v = (raw ?? '').trim();
  if (v.length <= maxBlockedReasonLength) return v;
  return v.substring(0, maxBlockedReasonLength);
}

/// Normalizes a todo's dependency list: trims entries, drops empties and
/// duplicates, caps the list at [maxTodoDependencies] entries.
List<String> clampTodoDependencies(List<String>? raw) {
  if (raw == null) return const <String>[];
  final List<String> out = <String>[];
  for (final String dep in raw) {
    final String v = dep.trim();
    if (v.isNotEmpty && !out.contains(v)) out.add(v);
    if (out.length >= maxTodoDependencies) break;
  }
  return out;
}

/// Upper bound for plan size: keeps a runaway model from flooding the
/// chat (and the wire) with an endless todo list.
const int maxTodoItems = 50;

/// How many times per run the agent may be nudged to keep working when it
/// tries to stop with an incomplete plan. A pure runaway guard — real
/// plans finish far below this.
const int maxPlanNudges = 20;

/// Parses the `todos` argument of a `todo_write` tool call defensively:
/// accepts the decoded JSON array, skips malformed entries, trims content
/// and normalizes statuses, then assigns stable positional ids ('1','2',
/// ...) to entries that did not carry one. Returns only valid items.
List<TodoItem> parseTodoList(Object? raw) {
  if (raw is! List<dynamic>) return const <TodoItem>[];
  final List<TodoItem> out = <TodoItem>[];
  for (final Object? entry in raw) {
    if (out.length >= maxTodoItems) break;
    if (entry is! Map<String, dynamic>) {
      if (entry is Map) {
        final TodoItem? item = _todoItemFromLoose(entry);
        if (item != null) out.add(item);
      }
      continue;
    }
    final String content = (entry['content'] ?? entry['text'] ?? '')
        .toString()
        .trim();
    if (content.isEmpty) continue;
    final TodoStatus status = todoStatusFromName(entry['status']?.toString());
    final String reason = clampBlockedReason(
      entry['blocked_reason']?.toString(),
    );
    // Contract: a blocked todo without a reason is degraded to pending —
    // a blocked step the user cannot understand is worse than one that
    // simply looks not-started.
    final TodoStatus effective =
        (status == TodoStatus.blocked && reason.isEmpty)
        ? TodoStatus.pending
        : status;
    out.add(
      TodoItem(
        content: content.length > 500 ? content.substring(0, 500) : content,
        status: effective,
        id: entry['id']?.toString() ?? '',
        blockedReason: reason,
        dependsOn: clampTodoDependencies(
          (entry['depends_on'] as List<dynamic>? ??
                  entry['dependsOn'] as List<dynamic>?)
              ?.map((Object? e) => e.toString())
              .toList(),
        ),
      ),
    );
  }
  // Stable positional ids: entries without an explicit id inherit their
  // 1-based position, and duplicates are re-uniqued, so UI keys, the
  // coordinator and depends_on references stay meaningful.
  final Set<String> seen = <String>{};
  for (int i = 0; i < out.length; i++) {
    String id = out[i].id;
    if (id.isEmpty || seen.contains(id)) id = '${i + 1}';
    while (seen.contains(id)) {
      id = '$id.';
    }
    seen.add(id);
    out[i] = out[i].copyWith(id: id);
  }
  return out;
}

TodoItem? _todoItemFromLoose(Map<Object?, Object?> entry) {
  final Object? content = entry['content'] ?? entry['text'];
  final String text = content?.toString().trim() ?? '';
  if (text.isEmpty) return null;
  final TodoStatus status = todoStatusFromName(entry['status']?.toString());
  final String reason = clampBlockedReason(entry['blocked_reason']?.toString());
  return TodoItem(
    content: text.length > 500 ? text.substring(0, 500) : text,
    status: (status == TodoStatus.blocked && reason.isEmpty)
        ? TodoStatus.pending
        : status,
    id: entry['id']?.toString() ?? '',
    blockedReason: reason,
    dependsOn: clampTodoDependencies(
      (entry['depends_on'] as List<dynamic>? ??
              entry['dependsOn'] as List<dynamic>?)
          ?.map((Object? e) => e.toString())
          .toList(),
    ),
  );
}

/// True when at least one todo is not completed yet — the signal the
/// agent loop uses to keep working instead of stopping early.
bool hasIncompleteTodos(List<TodoItem> todos) =>
    todos.any((TodoItem t) => t.status != TodoStatus.completed);

/// True when the plan still contains work the agent can act on right
/// now: pending or in-progress steps. Blocked steps are NOT actionable —
/// they must not keep the loop spinning forever.
bool hasActionableTodos(List<TodoItem> todos) => todos.any(
  (TodoItem t) =>
      t.status == TodoStatus.pending || t.status == TodoStatus.inProgress,
);

/// True when at least one todo is blocked (with a reason) — the signal
/// for the UI to surface a warning and for the loop to ask the user.
bool hasBlockedTodos(List<TodoItem> todos) =>
    todos.any((TodoItem t) => t.status == TodoStatus.blocked);

/// Summarizes the plan state for nudge prompts: completed/total plus how
/// many steps are blocked, e.g. `3 done, 1 blocked, 2 remaining`.
String todoProgressSummary(List<TodoItem> todos) {
  final int done = todos
      .where((TodoItem t) => t.status == TodoStatus.completed)
      .length;
  final int blocked = todos
      .where((TodoItem t) => t.status == TodoStatus.blocked)
      .length;
  final int remaining = todos.length - done - blocked;
  return '$done done, $blocked blocked, $remaining remaining';
}

/// Returns the ids of [todos] whose dependencies are all completed —
/// the steps the coordinator may hand to subagents next.
List<TodoItem> readyTodos(List<TodoItem> todos) {
  final Map<String, TodoItem> byId = <String, TodoItem>{
    for (final TodoItem t in todos) t.id: t,
  };
  return todos
      .where(
        (TodoItem t) =>
            t.status != TodoStatus.completed &&
            t.dependsOn.every(
              (String dep) =>
                  !byId.containsKey(dep) ||
                  byId[dep]!.status == TodoStatus.completed,
            ),
      )
      .toList();
}

/// Lightweight entry shown in the drawer history.
class ChatSummary {
  const ChatSummary({
    required this.id,
    required this.title,
    required this.updatedAt,
  });
  final String id;
  final String title;
  final DateTime updatedAt;
}

/// One result of the global chat search: the session it belongs to, a
/// short snippet around the first match (title hits carry no [role]),
/// and the message timestamp used for ordering.
class ChatSearchHit {
  const ChatSearchHit({
    required this.sessionId,
    required this.title,
    required this.snippet,
    this.role,
    required this.createdAt,
  });

  final String sessionId;
  final String title;
  final String snippet;

  /// Role of the matching message; null when the match was the title.
  final Role? role;
  final DateTime createdAt;
}

/// A reusable prompt stored in the Prompt Library and insertable into the
/// composer with one tap (see Composer's bookmark button).
class PromptEntry {
  const PromptEntry({
    required this.id,
    required this.title,
    this.content = '',
    required this.createdAt,
  });

  final String id;
  final String title;
  final String content;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'title': title,
    'content': content,
    'createdAt': createdAt.toIso8601String(),
  };

  factory PromptEntry.fromJson(Map<String, dynamic> json) => PromptEntry(
    id: json['id'] as String? ?? newId(),
    title: json['title'] as String? ?? 'Prompt',
    content: _clampContent(json['content'] as String? ?? ''),
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
  );

  /// Upper bound for a stored prompt: keeps a runaway paste from bloating
  /// the prompts.json file (and the composer) forever.
  static const int maxContentLength = 8000;

  static String _clampContent(String content) =>
      content.length > maxContentLength
      ? content.substring(0, maxContentLength)
      : content;
}

/// App appearance: light, dark (original look) or follow the system.
enum ThemeModeSetting { system, light, dark }

ThemeModeSetting themeModeSettingFromName(String? name) {
  for (final ThemeModeSetting mode in ThemeModeSetting.values) {
    if (mode.name == name) return mode;
  }
  return ThemeModeSetting.dark; // v1.3.0 look preserved by default.
}

/// A named provider configuration. Every preset carries its own API key
/// (and base URL / model) so switching providers is a single tap.
/// Wire protocol used to talk to a provider (v1.49.4, per-provider
/// Engine setting in Settings → Providers).
enum LlmEngine {
  /// Per-model routing: Chat Completions first for most models, Anthropic
  /// Messages for Claude-family models, with the AgentRouter one-shot
  /// fallbacks (404/405 → Messages, 400 "use /v1/responses" → Responses).
  auto,

  /// Anthropic Messages protocol (POST `{base}/messages`).
  anthropic,

  /// OpenAI Chat Completions protocol (POST `{base}/chat/completions`).
  openai,

  /// OpenAI Responses API (POST `{base}/responses`) — required by models
  /// like gpt-6.1-sol that reject Chat Completions.
  openaiResponses,

  /// OpenCode Serve session protocol (opencode serve headless server, v2
  /// API: POST /api/session → /prompt → experimental/wait → read
  /// /message; Basic auth user 'opencode'). Driven by the OpenCodeServeClient
  /// transport.
  opencodeServe,

  /// v1.68.0 — OpenCode NATIVE: same session protocol as [opencodeServe]
  /// (same OpenCodeServeClient transport), but the `opencode serve` process
  /// is NOT a remote/paired server — the app itself boots it INSIDE an
  /// embedded Ubuntu 26.04 arm64 proot root (OpenCodeNativeRuntime):
  /// proot + loader ship in the APK's nativeLibraryDir (libproot.so,
  /// libproot-loader.so), the Ubuntu Base rootfs is downloaded and
  /// provisioned once (python3 + nodejs + opencode CLI), and serve listens
  /// on 127.0.0.1:4097. The runtime auto-starts on demand before the first
  /// request, so using the provider never requires Termux or a PC.
  opencodeNative,
}

/// Parses a persisted [LlmEngine] name; unknown/legacy values degrade to
/// [LlmEngine.auto] instead of crashing old installs. Pure function.
LlmEngine llmEngineFromName(String? name) {
  switch (name) {
    case 'anthropic':
      return LlmEngine.anthropic;
    case 'openai':
      return LlmEngine.openai;
    case 'openaiResponses':
      return LlmEngine.openaiResponses;
    case 'opencodeServe':
      return LlmEngine.opencodeServe;
    case 'opencodeNative':
      return LlmEngine.opencodeNative;
    default:
      return LlmEngine.auto;
  }
}

class ProviderPreset {
  const ProviderPreset({
    required this.id,
    required this.name,
    this.baseUrl = '',
    this.apiKey = '',
    this.model = '',
    this.modelsCache = const <String>[],
    this.engine = LlmEngine.auto,
  });

  final String id;
  final String name;
  final String baseUrl;
  final String apiKey;
  final String model;

  /// Model ids from the last successful `GET /models` fetch for this
  /// provider. Lets the model picker open instantly (and offline) with the
  /// models that actually exist on this provider.
  final List<String> modelsCache;

  /// Wire protocol for this provider (v1.49.4). Persisted per preset so
  /// switching providers also switches the engine; [LlmEngine.auto] is
  /// the default and keeps every existing provider behaving exactly as
  /// before.
  final LlmEngine engine;

  bool get hasKey => apiKey.trim().isNotEmpty;

  bool get hasModelsCache => modelsCache.isNotEmpty;

  ProviderPreset copyWith({
    String? name,
    String? baseUrl,
    String? apiKey,
    String? model,
    List<String>? modelsCache,
    LlmEngine? engine,
  }) => ProviderPreset(
    id: id,
    name: name ?? this.name,
    baseUrl: baseUrl ?? this.baseUrl,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
    modelsCache: modelsCache ?? this.modelsCache,
    engine: engine ?? this.engine,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'baseUrl': baseUrl,
    'apiKey': apiKey,
    'model': model,
    'modelsCache': modelsCache,
    'engine': engine.name,
  };

  factory ProviderPreset.fromJson(Map<String, dynamic> json) => ProviderPreset(
    id: json['id'] as String? ?? newId(),
    name: json['name'] as String? ?? 'Provider',
    baseUrl: json['baseUrl'] as String? ?? '',
    apiKey: json['apiKey'] as String? ?? '',
    model: json['model'] as String? ?? '',
    modelsCache: ((json['modelsCache'] as List<dynamic>?) ?? const <dynamic>[])
        .map((Object? e) => e.toString())
        .toList(),
    engine: llmEngineFromName(json['engine'] as String?),
  );
}

/// Kind of a chat attachment, drives how it is fed to the model.
enum AttachmentKind { image, text, other }

/// A file attached by the user to a chat message.
class ChatAttachment {
  const ChatAttachment({
    required this.name,
    required this.path,
    required this.sizeBytes,
    required this.kind,
  });

  final String name;
  final String path;
  final int sizeBytes;
  final AttachmentKind kind;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'path': path,
    'sizeBytes': sizeBytes,
    'kind': kind.name,
  };

  factory ChatAttachment.fromJson(Map<String, dynamic> json) => ChatAttachment(
    name: json['name'] as String? ?? 'file',
    path: json['path'] as String? ?? '',
    sizeBytes: json['sizeBytes'] as int? ?? 0,
    kind: AttachmentKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => AttachmentKind.other,
    ),
  );
}

/// A reusable prompt context block the user can create, edit, enable and
/// delete in the Context Manager. Enabled entries are injected into the
/// system prompt of every request.
class ContextEntry {
  const ContextEntry({
    required this.id,
    required this.name,
    this.content = '',
    this.enabled = false,
  });

  final String id;
  final String name;
  final String content;

  /// Whether this entry is currently applied to conversations.
  final bool enabled;

  ContextEntry copyWith({String? name, String? content, bool? enabled}) =>
      ContextEntry(
        id: id,
        name: name ?? this.name,
        content: content ?? this.content,
        enabled: enabled ?? this.enabled,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'content': content,
    'enabled': enabled,
  };

  factory ContextEntry.fromJson(Map<String, dynamic> json) => ContextEntry(
    id: json['id'] as String? ?? newId(),
    name: json['name'] as String? ?? 'Context',
    content: json['content'] as String? ?? '',
    enabled: json['enabled'] as bool? ?? false,
  );
}

/// Allowed bounds of the max-steps setting (slider 1-100 + custom input).
const int minMaxSteps = 1;
const int maxMaxSteps = 100;
const int defaultMaxSteps = 6;

/// Absolute ceiling used when "Run until done" is enabled: the agent is
/// NOT bound by the max-steps setting and keeps working until the model
/// stops requesting tools (or the user presses Stop). The ceiling only
/// exists as a runaway guard against a provider looping forever — it is
/// far beyond any real task.
const int unboundedStepLimit = 10000;

int clampMaxSteps(Object? value) {
  final int parsed = value is int ? value : int.tryParse('$value') ?? 0;
  if (parsed < minMaxSteps) return minMaxSteps;
  if (parsed > maxMaxSteps) return maxMaxSteps;
  return parsed;
}

/// Bounds of the auto-retry settings (v1.30.0): how many times the agent
/// may re-attempt a failed turn / resume an interrupted task, and how long
/// (seconds) it waits before each retry — the wait grows with the attempt
/// (delay x attempt) so a struggling network gets progressively more room.
const int minAutoRetryAttempts = 1;
const int maxAutoRetryAttempts = 10;
const int defaultAutoRetryAttempts = 3;
const int minAutoRetryDelay = 0;
const int maxAutoRetryDelay = 60;
const int defaultAutoRetryDelay = 5;

int clampAutoRetryAttempts(Object? value) {
  final int parsed = value is int ? value : int.tryParse('$value') ?? 0;
  if (parsed < minAutoRetryAttempts) return minAutoRetryAttempts;
  if (parsed > maxAutoRetryAttempts) return maxAutoRetryAttempts;
  return parsed;
}

int clampAutoRetryDelay(Object? value) {
  final int parsed = value is int ? value : int.tryParse('$value') ?? 0;
  if (parsed < minAutoRetryDelay) return minAutoRetryDelay;
  if (parsed > maxAutoRetryDelay) return maxAutoRetryDelay;
  return parsed;
}

/// v1.66.0 — bounds of the voice-call silence threshold: how long (in
/// seconds) the call keeps waiting after the last recognized words
/// before the accumulated utterance is flushed as ONE sentence and
/// processed. 1s floors the value (faster than a recognizer can
/// reliably end a phrase); 10s is a ceiling for very slow speakers —
/// past it the call feels broken anyway. Default 2.0 (the user-set
/// convention for a responsive sentence break).
const double minVoiceSilenceSeconds = 1.0;
const double maxVoiceSilenceSeconds = 10.0;
const double defaultVoiceSilenceSeconds = 2.0;

double clampVoiceSilenceSeconds(Object? value) {
  final double parsed = value is num
      ? value.toDouble()
      : double.tryParse('$value') ?? defaultVoiceSilenceSeconds;
  if (parsed < minVoiceSilenceSeconds) return minVoiceSilenceSeconds;
  if (parsed > maxVoiceSilenceSeconds) return maxVoiceSilenceSeconds;
  return parsed;
}

/// Guesses the [AttachmentKind] of a picked file from its extension.
AttachmentKind attachmentKindFor(String fileName) {
  final String ext = fileName.contains('.')
      ? fileName.split('.').last.toLowerCase()
      : '';
  const Set<String> images = <String>{
    'png',
    'jpg',
    'jpeg',
    'webp',
    'gif',
    'bmp',
    'heic',
  };
  const Set<String> texts = <String>{
    'txt',
    'md',
    'markdown',
    'csv',
    'tsv',
    'json',
    'yaml',
    'yml',
    'xml',
    'html',
    'htm',
    'css',
    'js',
    'mjs',
    'cjs',
    'ts',
    'tsx',
    'jsx',
    'dart',
    'py',
    'rb',
    'go',
    'rs',
    'java',
    'kt',
    'kts',
    'c',
    'h',
    'cpp',
    'hpp',
    'cs',
    'php',
    'sh',
    'bat',
    'ps1',
    'sql',
    'toml',
    'ini',
    'cfg',
    'conf',
    'log',
    'env',
    'gradle',
    'properties',
    'vue',
    'svelte',
    'swift',
  };
  if (images.contains(ext)) return AttachmentKind.image;
  if (texts.contains(ext)) return AttachmentKind.text;
  return AttachmentKind.other;
}

/// User-configurable application settings.
class AppSettings {
  AppSettings({
    this.providerName = 'OpenRouter',
    this.baseUrl = 'https://openrouter.ai/api/v1',
    this.apiKey = '',
    this.model = 'z-ai/glm-4.6',
    this.engine = LlmEngine.auto,
    this.agentMode = true,
    this.automationEnabled = true,
    this.maxSteps = defaultMaxSteps,
    this.runUntilDone = true,
    this.planFirst = true,
    this.runInBackground = true,
    // v1.67.0 — assistant standby: keep the process (foreground service
    // + wake lock) alive BETWEEN runs so the cron scheduler keeps firing
    // on time while the app sits in the background with the screen off.
    this.backgroundStandby = false,
    this.askRandomUa = true,
    this.autoTitle = true,
    this.appLockEnabled = false,
    this.notifyOnDone = true,
    this.checkUpdatesOnStart = true,
    this.ipSwitchWarnEnabled = false,
    this.autoRetryEnabled = true,
    this.autoRetryAttempts = defaultAutoRetryAttempts,
    this.autoRetryDelay = defaultAutoRetryDelay,
    this.deviceCommandsEnabled = false,
    this.languageCode = defaultLanguageCode,
    this.themeMode = ThemeModeSetting.dark,
    this.uaMode = UaMode.auto,
    this.uaDesktopId = 1,
    this.uaAndroidId = 1,
    // v1.57.0 — OpenCode Serve execution mode (chat-side delegation).
    this.opencodeExecutionMode = false,
    // v1.65.0 — OpenCode Serve control mode: 'fullControl' (default, the
    // agent fully drives the VM) or 'aiOnly' (plain LLM behavior, the
    // VM is untouched). Parsed with tryParseOpenCodeControlMode at the
    // seams; stored as the enum's name.
    this.opencodeControlMode = 'fullControl',
    // v1.58.0 — multilingual voice call system (voice_* services).
    this.voiceResponseLanguage = 'auto',
    this.voiceAutoDetect = true,
    this.voiceTtsVoice = '',
    this.voiceSpeechRate = 0.5,
    this.voiceTranslationMode = 'off',
    // v1.59.0 — AI-assisted voice processing: the raw STT transcript is
    // cleaned up by the configured AI provider before it is sent into the
    // open chat, instead of trusting the on-device recognizer verbatim.
    this.voiceAiProcessing = true,
    // v1.66.0 — the voice-call SILENCE THRESHOLD (seconds): after this
    // long with no new recognized words, the utterance collected so far
    // is flushed as ONE settled sentence and processed; the call keeps
    // listening for the next one. Clamped on the seams via
    // clampVoiceSilenceSeconds.
    this.voiceSilenceSeconds = defaultVoiceSilenceSeconds,
    List<ProviderPreset>? presets,
  }) : presets = presets ?? _defaultPresets();

  final String providerName;
  final String baseUrl;
  final String apiKey;
  final String model;

  /// v1.49.4 — wire protocol of the ACTIVE provider, synced from the
  /// preset when the user saves/switches providers. Every LlmConfig built
  /// from settings carries it so all transports (chat, agent compose,
  /// polish, subagents) speak the same protocol.
  final LlmEngine engine;

  final bool agentMode;
  final bool automationEnabled;
  final int maxSteps;

  /// When true (default) the agent loop is NOT capped by [maxSteps]: it
  /// keeps calling tools until the model produces its final answer or the
  /// user presses Stop. When false, [maxSteps] is enforced and hitting it
  /// pauses the work with a visible explanation instead of stopping
  /// silently.
  final bool runUntilDone;

  /// When true (default) agent mode always starts a task by writing a
  /// todo plan (`todo_write`) and keeps working through it: the loop
  /// nudges the model to continue while any todo is still incomplete.
  final bool planFirst;

  /// Keep the agent task running when the user leaves the app (Android
  /// foreground service + wake lock + progress notification).
  final bool runInBackground;

  /// v1.67.0 — assistant standby: when true, the app keeps a persistent
  /// foreground-service hold (with a standby notification) BETWEEN agent
  /// runs, so Android cannot freeze the process and the cron scheduler
  /// keeps firing its jobs on time while the app is minimized or the
  /// screen is off. Off by default (battery-friendliness); toggled from
  /// Settings and the Cron screen, re-applied at every boot.
  final bool backgroundStandby;

  /// When true (default) tapping "New chat" offers a dialog asking whether
  /// the embedded browser should switch to a different, randomly picked
  /// User-Agent for the next conversation. Disable to skip the prompt.
  final bool askRandomUa;

  /// When true the app shows a lock screen (biometric, PIN fallback)
  /// on app start and every time it is resumed from the background
  /// (v1.18.0). The PIN itself is stored OUTSIDE [AppSettings] — see
  /// AppLockService — so it never travels inside settings backups.
  final bool appLockEnabled;

  /// When true (default) a local notification is posted when an agent run
  /// finishes while the app is in the background (v1.18.0).
  final bool notifyOnDone;

  /// v1.44.0 — when true (default) the app pings the GitHub Releases API
  /// once at startup and shows an update banner when a newer tag exists.
  /// Sideloaded APKs have no Play Store to nudge the user, so this is the
  /// only update signal. Fully off-switchable (privacy) in Settings.
  final bool checkUpdatesOnStart;

  /// v1.48.0 — when true, every user-initiated chat switch first fetches
  /// the current public IP and compares it with the last IP recorded for
  /// the TARGET chat; a match shows a confirmation dialog before the
  /// switch proceeds (the user can cancel and stay in the current chat).
  /// OFF by default: it makes one small network request per switch and is
  /// only useful for users juggling distinct network identities (VPN/proxy
  /// rotation). When the IP cannot be determined the check degrades
  /// silently to "no warning, proceed" — it never blocks a switch.
  final bool ipSwitchWarnEnabled;

  /// v1.30.0 auto-retry: when true (default), a failed LLM turn (network
  /// error, weak connection, dropped stream, transient provider HTTP
  /// 429/5xx) is re-attempted automatically, and a task that stopped
  /// mid-way is RESUMED from its transcript — an unfinished todo plan is
  /// picked back up instead of staying stalled. The retry count and the
  /// wait between attempts are user-configurable.
  final bool autoRetryEnabled;

  /// Max automatic re-attempts per failure (1-10, default 3).
  final int autoRetryAttempts;

  /// Base wait in seconds before the n-th retry: delay x n, so the wait
  /// grows with each attempt (0-60 s, default 5 s).
  final int autoRetryDelay;

  /// v1.31.0 — master switch for chat-module device commands
  /// (`zagents.device.shell`). OFF by default: only rooted phones can use
  /// it meaningfully, and it gates a capability with system-wide impact
  /// (airplane mode, VPN, ...). Modules that declare the `device`
  /// permission additionally ask for consent at activation.
  final bool deviceCommandsEnabled;

  /// When true (default) conversations created from the automatic prompt
  /// prefix get a short model-generated title after the first answer.
  /// Renamed conversations are never retitled.
  final bool autoTitle;

  /// UI language: 'en' (default) or 'id'. See lib/l10n/app_strings.dart.
  final String languageCode;

  /// Appearance preference.
  final ThemeModeSetting themeMode;

  /// User-Agent selection mode for the embedded browser surfaces.
  final UaMode uaMode;

  /// Sticky User-Agent selection per category (ids into the UA database).
  /// The pick survives restarts and only changes when the user rotates it —
  /// session stability beats novelty.
  final int uaDesktopId;
  final int uaAndroidId;

  /// v1.57.0 — when true AND the active engine is OpenCode Serve, a chat
  /// message is delegated to the connected `opencode serve` VM for
  /// autonomous multi-step execution (the OpenCode task runner) instead
  /// of a plain streamed completion. OFF by default: plain chat behavior.
  final bool opencodeExecutionMode;

  /// v1.65.0 — OpenCode Serve control mode, the enum NAME of the
  /// [OpenCodeControlMode] the user picked: 'fullControl' (default —
  /// the session ruleset allows the agent everything on the VM) or
  /// 'aiOnly' (deny-all ruleset — the server sends the model ZERO
  /// tools, so the provider behaves like any other plain LLM and task
  /// delegation refuses to run). Kept as a string so settings JSON
  /// stays schemaless like the other string-enum fields; an unknown
  /// value parses back to fullControl.
  final String opencodeControlMode;

  /// v1.58.0 — base language the agent answers in during voice calls:
  /// 'auto' (default) follows the detected spoken language, otherwise a
  /// base code from the voice language registry (e.g. 'id').
  final String voiceResponseLanguage;

  /// v1.58.0 — when true (default) each turn's spoken language is
  /// auto-detected from the transcript instead of trusting one fixed
  /// locale picked at the start of the call.
  final bool voiceAutoDetect;

  /// v1.58.0 — engine voice name used for TTS; '' (default) lets the
  /// engine choose the voice matching the response language.
  final String voiceTtsVoice;

  /// v1.58.0 — TTS speech rate, 0.5 (natural pace) by default. Stored as
  /// given; consumers clamp to the 0.1..2.0 range when they use it.
  final double voiceSpeechRate;

  /// v1.58.0 — live translation of the spoken conversation: 'off'
  /// (default), 'once' (translate the last turn) or 'continuous' (every
  /// turn).
  final String voiceTranslationMode;

  /// v1.59.0 — when true (default) each settled utterance is first refined
  /// by the AI provider (filler removal, punctuation, misrecognition
  /// fixes) before it lands in the open chat; when false the raw local
  /// recognizer transcript is sent verbatim.
  final bool voiceAiProcessing;

  /// v1.66.0 — the voice-call SILENCE THRESHOLD in seconds: how long the
  /// call waits after the last recognized words with no new sound before
  /// the accumulated speech is flushed as ONE settled sentence and sent
  /// to the AI like a typed prompt (the call stays open and listening —
  /// only the hang-up ends it). Defaults to 2.0; clamped to 1.0..10.0 at
  /// the seams.
  final double voiceSilenceSeconds;

  /// Provider presets, each with its own API key. The active connection is
  /// still [providerName]/[baseUrl]/[apiKey]/[model]; switching a preset
  /// copies its values into the active fields.
  final List<ProviderPreset> presets;

  /// The preset backing the active connection ([providerName]), if any.
  ProviderPreset? get activePreset {
    for (final ProviderPreset p in presets) {
      if (p.name == providerName) return p;
    }
    return null;
  }

  AppSettings copyWith({
    String? providerName,
    String? baseUrl,
    String? apiKey,
    String? model,
    LlmEngine? engine,
    bool? agentMode,
    bool? automationEnabled,
    Object? maxSteps,
    bool? runUntilDone,
    bool? planFirst,
    bool? runInBackground,
    bool? backgroundStandby,
    bool? askRandomUa,
    bool? autoTitle,
    bool? appLockEnabled,
    bool? notifyOnDone,
    bool? checkUpdatesOnStart,
    bool? ipSwitchWarnEnabled,
    bool? autoRetryEnabled,
    Object? autoRetryAttempts,
    Object? autoRetryDelay,
    bool? deviceCommandsEnabled,
    String? languageCode,
    ThemeModeSetting? themeMode,
    UaMode? uaMode,
    int? uaDesktopId,
    int? uaAndroidId,
    bool? opencodeExecutionMode,
    String? opencodeControlMode,
    String? voiceResponseLanguage,
    bool? voiceAutoDetect,
    String? voiceTtsVoice,
    double? voiceSpeechRate,
    String? voiceTranslationMode,
    bool? voiceAiProcessing,
    double? voiceSilenceSeconds,
    List<ProviderPreset>? presets,
  }) => AppSettings(
    providerName: providerName ?? this.providerName,
    baseUrl: baseUrl ?? this.baseUrl,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
    engine: engine ?? this.engine,
    agentMode: agentMode ?? this.agentMode,
    automationEnabled: automationEnabled ?? this.automationEnabled,
    maxSteps: clampMaxSteps(maxSteps ?? this.maxSteps),
    runUntilDone: runUntilDone ?? this.runUntilDone,
    planFirst: planFirst ?? this.planFirst,
    runInBackground: runInBackground ?? this.runInBackground,
    backgroundStandby: backgroundStandby ?? this.backgroundStandby,
    askRandomUa: askRandomUa ?? this.askRandomUa,
    autoTitle: autoTitle ?? this.autoTitle,
    appLockEnabled: appLockEnabled ?? this.appLockEnabled,
    notifyOnDone: notifyOnDone ?? this.notifyOnDone,
    checkUpdatesOnStart: checkUpdatesOnStart ?? this.checkUpdatesOnStart,
    ipSwitchWarnEnabled: ipSwitchWarnEnabled ?? this.ipSwitchWarnEnabled,
    autoRetryEnabled: autoRetryEnabled ?? this.autoRetryEnabled,
    autoRetryAttempts: clampAutoRetryAttempts(
      autoRetryAttempts ?? this.autoRetryAttempts,
    ),
    autoRetryDelay: clampAutoRetryDelay(autoRetryDelay ?? this.autoRetryDelay),
    deviceCommandsEnabled: deviceCommandsEnabled ?? this.deviceCommandsEnabled,
    languageCode: languageCode ?? this.languageCode,
    themeMode: themeMode ?? this.themeMode,
    uaMode: uaMode ?? this.uaMode,
    uaDesktopId: uaDesktopId ?? this.uaDesktopId,
    uaAndroidId: uaAndroidId ?? this.uaAndroidId,
    opencodeExecutionMode: opencodeExecutionMode ?? this.opencodeExecutionMode,
    opencodeControlMode: opencodeControlMode ?? this.opencodeControlMode,
    voiceResponseLanguage: voiceResponseLanguage ?? this.voiceResponseLanguage,
    voiceAutoDetect: voiceAutoDetect ?? this.voiceAutoDetect,
    voiceTtsVoice: voiceTtsVoice ?? this.voiceTtsVoice,
    voiceSpeechRate: voiceSpeechRate ?? this.voiceSpeechRate,
    voiceTranslationMode: voiceTranslationMode ?? this.voiceTranslationMode,
    voiceAiProcessing: voiceAiProcessing ?? this.voiceAiProcessing,
    voiceSilenceSeconds: clampVoiceSilenceSeconds(
      voiceSilenceSeconds ?? this.voiceSilenceSeconds,
    ),
    presets: presets ?? this.presets,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'providerName': providerName,
    'baseUrl': baseUrl,
    'apiKey': apiKey,
    'model': model,
    'engine': engine.name,
    'agentMode': agentMode,
    'automationEnabled': automationEnabled,
    'maxSteps': maxSteps,
    'runUntilDone': runUntilDone,
    'planFirst': planFirst,
    'runInBackground': runInBackground,
    'backgroundStandby': backgroundStandby,
    'askRandomUa': askRandomUa,
    'autoTitle': autoTitle,
    'appLockEnabled': appLockEnabled,
    'notifyOnDone': notifyOnDone,
    'checkUpdatesOnStart': checkUpdatesOnStart,
    'ipSwitchWarnEnabled': ipSwitchWarnEnabled,
    'autoRetryEnabled': autoRetryEnabled,
    'autoRetryAttempts': autoRetryAttempts,
    'autoRetryDelay': autoRetryDelay,
    'deviceCommandsEnabled': deviceCommandsEnabled,
    'languageCode': languageCode,
    'themeMode': themeMode.name,
    'uaMode': uaMode.name,
    'uaDesktopId': uaDesktopId,
    'uaAndroidId': uaAndroidId,
    'opencodeExecutionMode': opencodeExecutionMode,
    'opencodeControlMode': opencodeControlMode,
    'voiceResponseLanguage': voiceResponseLanguage,
    'voiceAutoDetect': voiceAutoDetect,
    'voiceTtsVoice': voiceTtsVoice,
    'voiceSpeechRate': voiceSpeechRate,
    'voiceTranslationMode': voiceTranslationMode,
    'voiceAiProcessing': voiceAiProcessing,
    'voiceSilenceSeconds': voiceSilenceSeconds,
    'presets': presets.map((p) => p.toJson()).toList(),
  };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final AppSettings settings = AppSettings(
      providerName: json['providerName'] as String? ?? 'OpenRouter',
      baseUrl: json['baseUrl'] as String? ?? 'https://openrouter.ai/api/v1',
      apiKey: json['apiKey'] as String? ?? '',
      model: json['model'] as String? ?? 'z-ai/glm-4.6',
      engine: llmEngineFromName(json['engine'] as String?),
      agentMode: json['agentMode'] as bool? ?? true,
      automationEnabled: json['automationEnabled'] as bool? ?? true,
      maxSteps: clampMaxSteps(json['maxSteps'] ?? defaultMaxSteps),
      runUntilDone: json['runUntilDone'] as bool? ?? true,
      planFirst: json['planFirst'] as bool? ?? true,
      runInBackground: json['runInBackground'] as bool? ?? true,
      backgroundStandby: json['backgroundStandby'] as bool? ?? false,
      askRandomUa: json['askRandomUa'] as bool? ?? true,
      autoTitle: json['autoTitle'] as bool? ?? true,
      appLockEnabled: json['appLockEnabled'] as bool? ?? false,
      notifyOnDone: json['notifyOnDone'] as bool? ?? true,
      checkUpdatesOnStart: json['checkUpdatesOnStart'] as bool? ?? true,
      ipSwitchWarnEnabled: json['ipSwitchWarnEnabled'] as bool? ?? false,
      autoRetryEnabled: json['autoRetryEnabled'] as bool? ?? true,
      autoRetryAttempts: clampAutoRetryAttempts(
        json['autoRetryAttempts'] ?? defaultAutoRetryAttempts,
      ),
      autoRetryDelay: clampAutoRetryDelay(
        json['autoRetryDelay'] ?? defaultAutoRetryDelay,
      ),
      deviceCommandsEnabled: json['deviceCommandsEnabled'] as bool? ?? false,
      languageCode: json['languageCode'] as String? ?? defaultLanguageCode,
      themeMode: themeModeSettingFromName(json['themeMode'] as String?),
      uaMode: uaModeFromName(json['uaMode'] as String?),
      uaDesktopId: json['uaDesktopId'] as int? ?? 1,
      uaAndroidId: json['uaAndroidId'] as int? ?? 1,
      opencodeExecutionMode: json['opencodeExecutionMode'] as bool? ?? false,
      opencodeControlMode:
          json['opencodeControlMode'] as String? ?? 'fullControl',
      voiceResponseLanguage: json['voiceResponseLanguage'] as String? ?? 'auto',
      voiceAutoDetect: json['voiceAutoDetect'] as bool? ?? true,
      voiceTtsVoice: json['voiceTtsVoice'] as String? ?? '',
      voiceSpeechRate: json['voiceSpeechRate'] is num
          ? (json['voiceSpeechRate'] as num).toDouble()
          : 0.5,
      voiceTranslationMode: json['voiceTranslationMode'] as String? ?? 'off',
      voiceAiProcessing: json['voiceAiProcessing'] as bool? ?? true,
      voiceSilenceSeconds: clampVoiceSilenceSeconds(
        json['voiceSilenceSeconds'] ?? defaultVoiceSilenceSeconds,
      ),
      presets: (json['presets'] as List<dynamic>?)
          ?.whereType<Map<String, dynamic>>()
          .map(ProviderPreset.fromJson)
          .toList(),
    );
    return settings._withPresetMigration();
  }

  /// One-time migration from pre-1.4.0 storage: presets were not persisted
  /// (or the legacy single API key moved to another preset). Seeds the
  /// built-in provider list and assigns the active key/model to the preset
  /// matching [providerName] so nothing the user typed is ever lost.
  AppSettings _withPresetMigration() {
    final Map<String, ProviderPreset> byName = <String, ProviderPreset>{
      for (final ProviderPreset p in presets) p.name: p,
    };
    final List<ProviderPreset> merged = <ProviderPreset>[];
    for (final String name in providerPresets.keys) {
      final ProviderPreset existing =
          byName[name] ??
          ProviderPreset(
            id: newId(),
            name: name,
            baseUrl: providerPresets[name] ?? '',
          );
      final bool isActivePreset = name == providerName;
      merged.add(
        existing.copyWith(
          // Carry the legacy single key/model into the active preset.
          apiKey: existing.hasKey || !isActivePreset ? null : apiKey,
          model: existing.model.isNotEmpty || !isActivePreset ? null : model,
          baseUrl: (existing.baseUrl.isNotEmpty || !isActivePreset)
              ? null
              : baseUrl,
        ),
      );
      byName.remove(name);
    }
    // Custom presets created by the user survive at the end.
    merged.addAll(byName.values);
    return AppSettings(
      providerName: providerName,
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      // RULE (v1.48.0 audit): EVERY AppSettings field must be forwarded
      // here too — this reconstruction rebuilds the object after fromJson,
      // so a missing line silently resets that field on every restart.
      engine: engine,
      agentMode: agentMode,
      automationEnabled: automationEnabled,
      maxSteps: maxSteps,
      runUntilDone: runUntilDone,
      planFirst: planFirst,
      runInBackground: runInBackground,
      // v1.67.0 — forwarded per the RULE above.
      backgroundStandby: backgroundStandby,
      askRandomUa: askRandomUa,
      autoTitle: autoTitle,
      appLockEnabled: appLockEnabled,
      notifyOnDone: notifyOnDone,
      // v1.47.1 fix: this reconstruction previously dropped the field, so
      // load() reset the toggle to the default (true) on EVERY restart —
      // the deterministic "off again after reopening the app" bug, even
      // when the JSON on disk was persisted correctly.
      // RULE (v1.48.0 audit): EVERY AppSettings field must be forwarded
      // here too — this reconstruction rebuilds the object after fromJson,
      // so a missing line silently resets that field on every restart.
      checkUpdatesOnStart: checkUpdatesOnStart,
      ipSwitchWarnEnabled: ipSwitchWarnEnabled,
      autoRetryEnabled: autoRetryEnabled,
      autoRetryAttempts: autoRetryAttempts,
      autoRetryDelay: autoRetryDelay,
      deviceCommandsEnabled: deviceCommandsEnabled,
      languageCode: languageCode,
      themeMode: themeMode,
      uaMode: uaMode,
      uaDesktopId: uaDesktopId,
      uaAndroidId: uaAndroidId,
      // v1.57.0 — forwarded per the RULE above.
      opencodeExecutionMode: opencodeExecutionMode,
      // v1.65.0 — forwarded per the RULE above.
      opencodeControlMode: opencodeControlMode,
      // v1.58.0 — forwarded per the RULE above.
      voiceResponseLanguage: voiceResponseLanguage,
      voiceAutoDetect: voiceAutoDetect,
      voiceTtsVoice: voiceTtsVoice,
      voiceSpeechRate: voiceSpeechRate,
      voiceTranslationMode: voiceTranslationMode,
      // v1.59.0 — forwarded per the RULE above.
      voiceAiProcessing: voiceAiProcessing,
      // v1.66.0 — forwarded per the RULE above.
      voiceSilenceSeconds: voiceSilenceSeconds,
      presets: merged,
    );
  }

  /// Seeds the built-in preset list (all with empty keys).
  ///
  /// v1.55.0 — presets listed in [providerDefaultEngines] are seeded with
  /// their pinned engine (OpenCode Serve speaks the session protocol from
  /// the very first call, before any fetch ever happens).
  static List<ProviderPreset> _defaultPresets() => <ProviderPreset>[
    for (final MapEntry<String, String> e in providerPresets.entries)
      ProviderPreset(
        id: newId(),
        name: e.key,
        baseUrl: e.value,
        engine: providerDefaultEngines[e.key] ?? LlmEngine.auto,
      ),
  ];
}

/// Base URL presets for well-known OpenAI-compatible providers.
///
/// InferHub (https://inferhub.dev) exposes an OpenAI-compatible inference
/// API at api.inferhub.dev with keys of the form `sk-airo-…`.
///
/// Nvidia NIM (https://build.nvidia.com) serves an OpenAI-compatible API at
/// integrate.api.nvidia.com with keys of the form `nvapi-…`; model ids are
/// namespaced by their publisher (`deepseek-ai/deepseek-v4.1-flash`,
/// `meta/llama-3.3-70b-instruct`, …). Plain Bearer auth, no custom headers.
///
/// Local AI (v1.51.0) targets the on-device llama-server managed by
/// Settings → Ollama Manage: it speaks the OpenAI-compatible API on
/// 127.0.0.1:11434 and needs no API key. The preset's model stays EMPTY on
/// purpose — users pick the alias of whichever local model is actually
/// running (Server tab → “Use in chat” writes it here), so the built-in
/// preset count becomes 10.
///
/// OpenCode Serve (v1.55.0) is the `opencode serve` headless HTTP server
/// (default port 4096): the preset ships http://127.0.0.1:4096, the
/// "API key" field holds the password the server was started with
/// (OPENCODE_PASSWORD on the server, Basic auth user 'opencode'), and the
/// model list is fetched LIVE from GET /api/model — never pre-filled.
/// It sits directly under OpenCode Native (v1.68.0) at the picker's top.
/// Since v1.57.0 the preset also powers the execution engine (the
/// OpenCode Tasks screen and chat execution mode run on this same
/// server), and the password field doubles as the VM access credential.
///
/// v1.68.0 — OpenCode NATIVE tops the list: a fully EMBEDDED opencode
/// environment (Ubuntu 26.04 arm64 inside proot, provisioned with
/// python3 + nodejs + the opencode CLI) that the app boots itself on
/// 127.0.0.1:4097. No Termux, no PC, no paired server: installing is one
/// tap in Settings and the runtime auto-starts before the first chat
/// request. The "API key" field is managed by the runtime (a generated
/// OPENCODE_PASSWORD) and the model list is fetched live from the
/// server, so nothing is pre-filled here either.
const Map<String, String> providerPresets = <String, String>{
  'OpenCode Native': 'http://127.0.0.1:4097',
  'OpenCode Serve': 'http://127.0.0.1:4096',
  'OpenRouter': 'https://openrouter.ai/api/v1',
  'InferHub': 'https://api.inferhub.dev/v1',
  'Z.AI': 'https://api.z.ai/api/paas/v4',
  'AgentRouter': 'https://agentrouter.org/v1',
  'Nvidia NIM': 'https://integrate.api.nvidia.com/v1',
  'OpenAI': 'https://api.openai.com/v1',
  'DeepSeek': 'https://api.deepseek.com/v1',
  'Groq': 'https://api.groq.com/openai/v1',
  'Local AI': 'http://127.0.0.1:11434/v1',
  'Custom': '',
};

/// Default model applied when switching provider presets and the current
/// model is empty or belongs to another provider's default. Providers whose
/// catalogs must be fetched (InferHub) map to null — the user picks from
/// the live model list instead.
///
/// Local AI (v1.51.0) is deliberately NOT listed: nothing in the app
/// requires every provider to be present here (lookups are by key and the
/// map has no runtime completeness consumer), and its "model" is the alias
/// of whichever local model is currently running — chosen on the Ollama
/// Manage Server tab, not pre-fillable with a static default. The preset
/// therefore ships with an empty model instead.
const Map<String, String?> providerDefaultModels = <String, String?>{
  // OpenCode Serve (v1.55.0) & OpenCode Native (v1.68.0): catalogs come
  // from their own GET /api/model (session API) and are fetched live,
  // like InferHub — nothing is pre-filled.
  'OpenCode Serve': null,
  'OpenCode Native': null,
  'OpenRouter': 'z-ai/glm-4.6',
  'InferHub': null,
  'Z.AI': 'glm-4.6',
  // AgentRouter: ships the room-browser-proven working default so the
  // provider answers on the very first try (user-reported working
  // configuration: gpt-6-astra). The model list is still fetchable live
  // from GET /models — this is only the pre-filled suggestion.
  'AgentRouter': 'gpt-6-astra',
  // Nvidia NIM: pre-filled with the publisher-namespaced model from the
  // official integrate.api.nvidia.com quickstart sample; the full list is
  // fetchable live from GET /models once an nvapi-… key is saved.
  'Nvidia NIM': 'deepseek-ai/deepseek-v4.1-flash',
  'OpenAI': 'gpt-4.1',
  'DeepSeek': 'deepseek-chat',
  'Groq': 'llama-3.3-70b-versatile',
  'Custom': null,
};

/// v1.55.0 — presets whose wire protocol is NOT [LlmEngine.auto]: they
/// speak a custom session-based API, so the engine has to be pinned the
/// moment the preset exists. Consulted when seeding default presets and
/// when the picker picks a known provider name, so a freshly chosen
/// OpenCode Serve preset speaks the right engine on the very first call.
///
/// v1.68.0 — OpenCode Native pins [LlmEngine.opencodeNative]: identical
/// wire protocol, but di.dart additionally boots the embedded proot
/// runtime before the first request lands.
const Map<String, LlmEngine> providerDefaultEngines = <String, LlmEngine>{
  'OpenCode Serve': LlmEngine.opencodeServe,
  'OpenCode Native': LlmEngine.opencodeNative,
};

/// Model suggestions (OpenRouter-style slugs) used as offline fallback when
/// the live catalog cannot be fetched. Users may type any model id.
const List<String> suggestedModels = <String>[
  'z-ai/glm-4.6',
  'anthropic/claude-sonnet-4.5',
  'openai/gpt-4.1',
  'google/gemini-2.5-pro',
  'deepseek/deepseek-chat-v3.1',
  'qwen/qwen3-max',
];

/// Page size used by every list in the app (model picker, providers,
/// files, sessions, contexts, libraries, ...). Kept small (5) so lists
/// stay comfortable on phones and the pager is predictable.
const int listPageSize = 5;

/// Builds [ProviderPreset]-compatible host label (scheme + host) for
/// display in provider lists, e.g. `https://api.inferhub.dev/v1` becomes
/// `api.inferhub.dev`. Returns the raw value when parsing fails.
String presetHostLabel(String baseUrl) {
  final Uri? uri = Uri.tryParse(baseUrl.trim());
  if (uri == null || uri.host.isEmpty) return baseUrl.trim();
  return uri.host;
}
