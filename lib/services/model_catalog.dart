import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'agentrouter_client.dart';
import 'opencode_client.dart';

/// One model entry from a provider's `GET /models` catalog.
class RemoteModel {
  const RemoteModel({
    required this.id,
    required this.name,
    this.contextLength,
    this.supportsTools = false,
    this.isFree = false,
  });

  final String id;

  /// Human-readable name; falls back to [id] when the provider does not
  /// supply one.
  final String name;

  /// Context window in tokens, when advertised.
  final int? contextLength;

  /// Whether the provider advertises tool/function-calling support.
  final bool supportsTools;

  /// Whether both prompt and completion pricing are zero.
  final bool isFree;

  /// Vendor prefix before the first `/` (e.g. `z-ai` in `z-ai/glm-4.6`),
  /// or an empty string for flat ids.
  String get vendor => id.contains('/') ? id.substring(0, id.indexOf('/')) : '';
}

/// Raised when the model catalog cannot be fetched or parsed.
class ModelCatalogException implements Exception {
  ModelCatalogException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// Fetches the model catalog from any OpenAI-compatible provider
/// (`GET {baseUrl}/models`): OpenRouter, InferHub, Z.AI, OpenAI, DeepSeek,
/// Groq, ... OpenCode Serve (v1.55.0) is the exception — its catalog comes
/// from its own session API (`GET {base}/api/model`), never OpenAI /models,
/// and is routed by the [LlmEngine.opencodeServe] engine flag. OpenCode
/// Native (v1.68.0) routes the same way — its server IS an opencode serve.
///
/// Parsing is deliberately defensive: providers ship different enrichment
/// fields on top of the plain OpenAI shape, and unknown shapes must degrade
/// to a simple list of ids instead of crashing the picker.
class ModelCatalogClient {
  ModelCatalogClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Future<List<RemoteModel>> fetchModels({
    required String baseUrl,
    required String apiKey,

    /// v1.55.0 — wire protocol of the provider: OpenCode Serve catalogs
    /// come from its own API (`GET /api/model`), not OpenAI /models.
    LlmEngine engine = LlmEngine.auto,
  }) async {
    if (engine == LlmEngine.opencodeServe ||
        engine == LlmEngine.opencodeNative) {
      return _fetchOpenCodeModels(baseUrl, apiKey);
    }
    final Uri url = Uri.parse(
      '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models',
    );
    final http.Request request = http.Request('GET', url)
      ..headers['Accept'] = 'application/json';
    // OpenRouter lists models publicly; InferHub and most others require the
    // key. Only send the header when we actually have one.
    if (apiKey.trim().isNotEmpty) {
      request.headers['Authorization'] = 'Bearer ${apiKey.trim()}';
    }
    // AgentRouter accepts BOTH auth headers and expects its Anthropic-flavor
    // branding on every request (discovery hits the same gateway as chat).
    final String? host = hostOf(baseUrl);
    final bool agentRouter = host != null && isAgentRouterHost(host);
    if (agentRouter) {
      if (apiKey.trim().isNotEmpty) {
        request.headers['x-api-key'] = apiKey.trim();
      }
      request.headers['anthropic-version'] = kAnthropicVersion;
      request.headers['User-Agent'] = kAgentRouterUserAgent;
    }

    final http.StreamedResponse response;
    try {
      response = await _client.send(request).timeout(_timeout);
    } on TimeoutException {
      throw ModelCatalogException('Request timed out.');
    } catch (e) {
      throw ModelCatalogException('Network error: $e');
    }

    final String body = await response.stream.bytesToString();
    if (response.statusCode == 401 || response.statusCode == 403) {
      if (agentRouter) {
        // The gateway answers auth failures with its own strings; WAF
        // challenges and key/deployment mismatches deserve actionable
        // messages instead of a bare "Unauthorized".
        if (looksLikeWafChallenge(body)) {
          throw ModelCatalogException(
            agentRouterWafMessage(),
            statusCode: response.statusCode,
          );
        }
        if (looksLikeInvalidApiKey(body)) {
          throw ModelCatalogException(
            agentRouterInvalidKeyMessage(),
            statusCode: response.statusCode,
          );
        }
      }
      throw ModelCatalogException(
        'Unauthorized — check the API key for this provider.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode != 200) {
      if (agentRouter && looksLikeWafChallenge(body)) {
        throw ModelCatalogException(
          agentRouterWafMessage(),
          statusCode: response.statusCode,
        );
      }
      throw ModelCatalogException(
        'HTTP ${response.statusCode}: ${_truncate(body)}',
        statusCode: response.statusCode,
      );
    }

    if (agentRouter) {
      // A 200 with an Aliyun WAF page (datacenter IP) parses as garbage —
      // surface the actionable message instead of a cryptic format error.
      if (looksLikeWafChallenge(body)) {
        throw ModelCatalogException(agentRouterWafMessage());
      }
      try {
        return parseAgentRouterCatalog(body);
      } on FormatException catch (e) {
        throw ModelCatalogException(
          'Unknown response format: ${_truncate(body)} ($e)',
        );
      }
    }
    return parseCatalog(body);
  }

  /// v1.55.0 — OpenCode Serve catalog: `GET {base}/api/model` with Basic
  /// auth (user 'opencode', password = OPENCODE_PASSWORD on the server).
  /// The payload is `{'location': {...}, 'data': [Model.Info, ...]}` where
  /// each Model.Info carries `id`, `providerID`, `name`, optional
  /// `capabilities.tools` and `limit.context`; ids are stored in the JOINED
  /// `providerID/id` form (the opencode model refs split them apart again
  /// later — [tryParseOpenCodeModelRef]).
  ///
  /// Known quirk (verified live): a cold location may answer `data: []` on
  /// the FIRST call — retry ONCE (~1s delay) before giving up.
  Future<List<RemoteModel>> _fetchOpenCodeModels(
    String baseUrl,
    String apiKey,
  ) async {
    final String base = baseUrl.replaceAll(RegExp(r'/+$'), '');
    final Uri url = Uri.parse('$base/api/model');

    for (int attempt = 0; attempt < 2; attempt++) {
      // A request can only be SENT once — rebuild it for the retry.
      final http.Request request = http.Request('GET', url)
        ..headers['Accept'] = 'application/json'
        ..headers['Authorization'] = openCodeBasicAuthHeader(apiKey.trim());

      final http.StreamedResponse response;
      try {
        response = await _client.send(request).timeout(_timeout);
      } on TimeoutException {
        throw ModelCatalogException('Request timed out.');
      } catch (e) {
        throw ModelCatalogException(
          'Could not reach the OpenCode Serve server at ${url.host} — '
          'check the URL.',
        );
      }

      final String body = await response.stream.bytesToString();
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw ModelCatalogException(
          'OpenCode Serve: wrong password (OPENCODE_PASSWORD on the server).',
          statusCode: response.statusCode,
        );
      }
      if (response.statusCode != 200) {
        throw ModelCatalogException(
          'HTTP ${response.statusCode}: ${_truncate(body)}',
          statusCode: response.statusCode,
        );
      }

      final List<RemoteModel> models = _parseOpenCodeCatalog(body);
      if (models.isNotEmpty) return models;
      // Cold location: the first call can answer `data: []` — wait a
      // beat and try exactly ONE more time before giving up.
      if (attempt == 0) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    return const <RemoteModel>[];
  }

  /// Parses a `GET /api/model` payload. Tolerant, repo parsing style:
  /// non-map rows are skipped, missing providerID degrades to the bare id,
  /// missing name/limit/capabilities degrade to defaults — never a crash.
  static List<RemoteModel> _parseOpenCodeCatalog(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (e) {
      throw ModelCatalogException('Malformed JSON: $e');
    }
    Object? rawData;
    if (decoded is Map<String, dynamic>) {
      rawData = decoded['data'];
    }
    if (rawData is! List) {
      throw ModelCatalogException('Unexpected catalog format.');
    }

    final List<RemoteModel> models = <RemoteModel>[];
    for (final Object? raw in rawData) {
      if (raw is! Map<String, dynamic>) continue;
      final String id = raw['id']?.toString().trim() ?? '';
      if (id.isEmpty) continue;
      final String providerId = raw['providerID']?.toString().trim() ?? '';
      // Stored ids keep the joined 'providerID/id' form; a missing
      // providerID is tolerated as the bare id.
      final String joinedId = providerId.isEmpty ? id : '$providerId/$id';

      final Object? rawName = raw['name'];
      final String name = (rawName is String && rawName.trim().isNotEmpty)
          ? rawName.trim()
          : joinedId;

      final Object? limit = raw['limit'];
      final Object? capabilities = raw['capabilities'];
      final bool supportsTools =
          capabilities is Map<String, dynamic> && capabilities['tools'] == true;

      models.add(
        RemoteModel(
          id: joinedId,
          name: name,
          contextLength: limit is Map<String, dynamic>
              ? _asInt(limit['context'])
              : null,
          supportsTools: supportsTools,
        ),
      );
    }
    return models;
  }

  /// Parses a catalog payload. Kept public for tests. Signature must stay
  /// `parseCatalog(String)` — subclasses in existing tests override it.
  List<RemoteModel> parseCatalog(String body) =>
      _parseCatalogBody(body, agentRouter: false);

  /// Anthropic-flavor parsing (AgentRouter): also accepts model entries of
  /// the shape `{id, display_name}` — `id` is used, falling back to
  /// `display_name`. The default [parseCatalog] stays byte-for-byte.
  /// Deliberately STATIC: `implements ModelCatalogClient` test doubles
  /// must not be forced to implement it.
  static List<RemoteModel> parseAgentRouterCatalog(String body) =>
      _parseCatalogBody(body, agentRouter: true);

  static List<RemoteModel> _parseCatalogBody(
    String body, {
    required bool agentRouter,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (e) {
      throw ModelCatalogException('Malformed JSON: $e');
    }

    List<dynamic>? items;
    if (decoded is List) {
      items = decoded;
    } else if (decoded is Map<String, dynamic>) {
      // `data` (OpenAI), `models` (some gateways), `result` (rare).
      items =
          (decoded['data'] ?? decoded['models'] ?? decoded['result'])
              as List<dynamic>?;
    }
    if (items == null) {
      throw ModelCatalogException('Unexpected catalog format.');
    }

    final List<RemoteModel> models = <RemoteModel>[];
    for (final Object? raw in items) {
      if (raw is! Map<String, dynamic>) continue;
      final RemoteModel? model = _parseModel(raw, agentRouter: agentRouter);
      if (model != null) models.add(model);
    }
    return models;
  }

  static RemoteModel? _parseModel(
    Map<String, dynamic> json, {
    required bool agentRouter,
  }) {
    // `id` is the OpenAI standard; tolerate `model`/`name` aliases. The
    // Anthropic-style catalog (AgentRouter) also allows `display_name`.
    final Object? rawId = agentRouter
        ? (json['id'] ?? json['display_name'] ?? json['model'] ?? json['name'])
        : (json['id'] ?? json['model'] ?? json['name']);
    final String id = rawId?.toString() ?? '';
    if (id.trim().isEmpty) return null;

    final Object? rawName = agentRouter
        ? (json['name'] ?? json['display_name'])
        : json['name'];
    final String name = (rawName is String && rawName.trim().isNotEmpty)
        ? rawName.trim()
        : id;

    return RemoteModel(
      id: id,
      name: name,
      contextLength: _asInt(json['context_length'] ?? json['context_size']),
      supportsTools: _detectTools(json),
      isFree: _detectFree(json['pricing']),
    );
  }

  /// Tool support signals across providers:
  /// * OpenRouter: `supported_parameters` contains `tools`.
  /// * Generic: `capabilities.tools == true`, `tools == true`,
  ///   `function_calling == true`.
  static bool _detectTools(Map<String, dynamic> json) {
    final Object? params = json['supported_parameters'];
    if (params is List) {
      return params.any((Object? p) => p?.toString() == 'tools');
    }
    final Object? capabilities = json['capabilities'];
    if (capabilities is Map<String, dynamic>) {
      return capabilities['tools'] == true;
    }
    return json['tools'] == true || json['function_calling'] == true;
  }

  /// Free when both prompt and completion price are zero
  /// (OpenRouter ships prices as strings, others may use numbers).
  static bool _detectFree(Object? pricing) {
    if (pricing is! Map<String, dynamic>) return false;
    final double? prompt = _asDouble(pricing['prompt']);
    final double? completion = _asDouble(pricing['completion']);
    if (prompt == null || completion == null) return false;
    return prompt <= 0 && completion <= 0;
  }

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static double? _asDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  String _truncate(String text) =>
      text.length <= 200 ? text : '${text.substring(0, 200)}...';

  static const Duration _timeout = Duration(seconds: 20);
}
