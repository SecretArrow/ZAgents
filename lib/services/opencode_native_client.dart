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
    Future<String?> Function()? modelResolver,
  }) : // The runtime field cannot be an initializing formal
       // (`this._runtime`): a PRIVATE named parameter would make the
       // constructor uncallable from di.dart — the same ignore the
       // OpenCodeServeClient seams carry.
       // ignore: prefer_initializing_formals
       _runtime = runtime,
       // The resolver is a plain callback seam — same private-field
       // shape as the runtime above.
       // ignore: prefer_initializing_formals
       _modelResolver = modelResolver,
       _inner = OpenCodeServeClient(client: client, modeReader: modeReader),
       super(client: client);

  final OpenCodeNativeRuntime _runtime;

  /// v1.70.0 — zero-setup model: a fresh OpenCode Native preset ships
  /// with no model (the catalog is only known once the server is up).
  /// When [complete] sees an empty model it asks this resolver (wired in
  /// di.dart to the live password-authenticated catalog + persistence)
  /// and uses the answer for the request.
  final Future<String?> Function()? _modelResolver;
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
    final String? pw = _runtime.password;
    if (effective.apiKey.trim().isEmpty && pw != null && pw.isNotEmpty) {
      effective = LlmConfig(
        baseUrl: effective.baseUrl,
        apiKey: pw,
        model: effective.model,
        maxTokens: effective.maxTokens,
        engine: effective.engine,
        conversationKey: effective.conversationKey,
      );
    }
    // v1.70.0 — resolve the model on a fresh preset so the user never
    // sees "model not set" for the embedded engine.
    if (effective.model.trim().isEmpty && _modelResolver != null) {
      final String? resolved = await _modelResolver();
      if (resolved != null && resolved.trim().isNotEmpty) {
        effective = LlmConfig(
          baseUrl: effective.baseUrl,
          apiKey: effective.apiKey,
          model: resolved.trim(),
          maxTokens: effective.maxTokens,
          engine: effective.engine,
          conversationKey: effective.conversationKey,
        );
      }
    }
    try {
      return await _inner.complete(
        config: effective,
        messages: messages,
        tools: tools,
        onDelta: onDelta,
        shouldAbort: shouldAbort,
        cancelKey: cancelKey,
      );
    } on LlmException catch (e) {
      // v1.70.1 — opencode's public models ride a free tier with a usage
      // quota; when it runs out, the server answers with a usage-limit
      // error (LIVE-observed). Append the practical escape hatches so
      // the chat error tells the user what to do instead of dead-ending.
      if (e.message.contains('Free usage limit reached')) {
        throw LlmException(
          '${e.message}\n\nOpenCode Native runs opencode\'s free public '
          'models, which have a usage quota. Try again later, or add your '
          'own provider API key to the opencode config inside the embedded '
          'machine to use paid models.',
          statusCode: e.statusCode,
        );
      }
      rethrow;
    }
  }
}
