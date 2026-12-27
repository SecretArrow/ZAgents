import 'package:http/http.dart' as http;

import 'llm_client.dart';
import 'opencode_client.dart';
import 'opencode_native_runtime.dart';

/// v1.68.0 — the chat transport for [LlmEngine.opencodeNative].
///
/// The wire protocol is IDENTICAL to OpenCode Serve (the server really is
/// `opencode serve` — it just runs inside the app's own embedded Ubuntu
/// proot instead of on a paired machine), so the whole session-protocol
/// machinery is delegated to a real [OpenCodeServeClient]. This wrapper
/// adds exactly two native affordances:
///
/// 1. **Auto-start** — [complete] first awaits
///    [OpenCodeNativeRuntime.ensureReady], so the first message to an
///    installed-but-stopped runtime boots proot + serve (and the second
///    message finds it running). A NOT-installed runtime fails fast with
///    a message that tells the user which Settings button to press.
/// 2. **Password fallback** — when the incoming [LlmConfig] carries no
///    API key, the runtime-generated OPENCODE_PASSWORD substitutes for
///    it (di.dart normally syncs the password into the provider preset;
///    this guard keeps a hand-cleared preset working anyway).
///
/// [inner] exposes the concrete [OpenCodeServeClient] because the tasks
/// screen and the VM tools want the v1.57.0 session surface
/// (ensureSession/runTurn/…), not just [LlmClient.complete].
class OpenCodeNativeClient extends LlmClient {
  // `client` must be forwarded to the super constructor AND mirrored into
  // the inner transport — one parameter, two destinations, so it cannot
  // be a plain super parameter (the same shape OpenCodeServeClient uses).
  // ignore: use_super_parameters
  OpenCodeNativeClient({
    required OpenCodeNativeRuntime runtime,
    http.Client? client,
    OpenCodeControlMode Function()? modeReader,
  }) : // The runtime field cannot be an initializing formal
       // (`this._runtime`): a PRIVATE named parameter would make the
       // constructor uncallable from di.dart — the same ignore the
       // OpenCodeServeClient seams carry.
       // ignore: prefer_initializing_formals
       _runtime = runtime,
       _inner = OpenCodeServeClient(client: client, modeReader: modeReader),
       super(client: client);

  final OpenCodeNativeRuntime _runtime;
  final OpenCodeServeClient _inner;

  /// The wrapped session-protocol transport.
  OpenCodeServeClient get inner => _inner;

  @override
  Future<AssistantTurn> complete({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    void Function(String delta)? onDelta,
    bool Function()? shouldAbort,
    Object? cancelKey,
  }) async {
    await _runtime.ensureReady();
    LlmConfig effective = config;
    if (config.apiKey.trim().isEmpty) {
      final String? pw = _runtime.password;
      if (pw != null && pw.isNotEmpty) {
        effective = LlmConfig(
          baseUrl: config.baseUrl,
          apiKey: pw,
          model: config.model,
          maxTokens: config.maxTokens,
          engine: config.engine,
          conversationKey: config.conversationKey,
        );
      }
    }
    return _inner.complete(
      config: effective,
      messages: messages,
      tools: tools,
      onDelta: onDelta,
      shouldAbort: shouldAbort,
      cancelKey: cancelKey,
    );
  }
}
