import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zagents/di.dart';
import 'package:zagents/l10n/app_strings.dart';
import 'package:zagents/models/models.dart';
import 'package:zagents/services/agentrouter_client.dart';
import 'package:zagents/services/model_catalog.dart';
import 'package:zagents/services/opencode_client.dart';

import '../support/test_doubles.dart';

// v1.55.0 OpenCode Serve provider — the integration surface that has to
// survive every future change, checked end to end here:
// * preset order (OpenCode Serve must lead the provider picker) and the
//   engine/model defaults that make the preset work from day one;
// * engine name parsing (persisted settings and catalog routing);
// * the /api/model catalog transport (Basic auth + the cold-location
//   empty-retry quirk) with the legacy /models path guarded;
// * the DI client switch (llmClientProvider);
// * the localized URL/password field hints.

/// Basic auth value the OpenCode Serve catalog transport must send:
/// 'Basic ' + base64('opencode:secret') — computed here so the test
/// checks the FORMAT itself, not the production helper.
final String _basicAuthSecret = 'Basic ${base64Encode(_secretBytes)}';

/// Password bytes kept in a separate declaration so the expected header
/// never relies on same-quote interpolation nesting.
const List<int> _secretBytes = <int>[
  0x6f,
  0x70,
  0x65,
  0x6e,
  0x63,
  0x6f,
  0x64,
  0x65,
  0x3a,
  0x73,
  0x65,
  0x63,
  0x72,
  0x65,
  0x74,
];

/// A `GET /api/model` payload entry as OpenCode Serve ships it.
Map<String, dynamic> _modelInfo() => <String, dynamic>{
  'id': 'claude-sonnet-4-5',
  'providerID': 'anthropic',
  'name': 'Claude Sonnet 4.5',
  'capabilities': <String, dynamic>{'tools': true},
  'limit': <String, dynamic>{'context': 200000},
};

http.StreamedResponse _jsonResponse(Object body, {int status = 200}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );

void main() {
  group('providerPresets order (user-facing picker)', () {
    test('OpenCode Serve is the first entry, OpenRouter follows', () {
      expect(providerPresets.keys.first, 'OpenCode Serve');
      expect(providerPresets['OpenCode Serve'], 'http://127.0.0.1:4096');
      expect(providerPresets.keys.elementAt(1), 'OpenRouter');
    });
  });

  group('llmEngineFromName', () {
    test('maps the persisted opencodeServe wire name', () {
      expect(llmEngineFromName('opencodeServe'), LlmEngine.opencodeServe);
    });

    test('unknown and null names degrade to auto, never crash', () {
      expect(llmEngineFromName('bogus'), LlmEngine.auto);
      expect(llmEngineFromName(null), LlmEngine.auto);
    });
  });

  group('provider defaults', () {
    test('engine is pinned to opencodeServe, model stays live', () {
      expect(providerDefaultEngines['OpenCode Serve'], LlmEngine.opencodeServe);
      expect(providerDefaultModels['OpenCode Serve'], isNull);
    });

    test('AppSettings() seeds the preset with the pinned engine', () {
      final AppSettings settings = AppSettings();
      expect(settings.presets.first.name, 'OpenCode Serve');
      expect(settings.presets.first.engine, LlmEngine.opencodeServe);
      expect(settings.presets.first.baseUrl, 'http://127.0.0.1:4096');
    });
  });

  group('ModelCatalogClient — OpenCode Serve engine', () {
    test('GETs /api/model with Basic auth and parses the payload', () async {
      Uri? capturedUrl;
      Map<String, String>? capturedHeaders;
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          capturedUrl = request.url;
          capturedHeaders = Map<String, String>.from(request.headers);
          return _jsonResponse(<String, dynamic>{
            'location': <String, dynamic>{'id': 'loc_1'},
            'data': <Map<String, dynamic>>[_modelInfo()],
          });
        }),
      );

      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'http://127.0.0.1:4096/',
        apiKey: 'secret',
        engine: LlmEngine.opencodeServe,
      );

      // Trailing slash stripped; the session API path — never /models.
      expect(capturedUrl.toString(), 'http://127.0.0.1:4096/api/model');
      // Basic auth is 'Basic ' + base64('opencode:<password>').
      expect(capturedHeaders?['Authorization'], _basicAuthSecret);
      expect(capturedHeaders?['Accept'], 'application/json');

      // Id stored joined (providerID/id), limit.context and tools carried.
      expect(models, hasLength(1));
      expect(models.single.id, 'anthropic/claude-sonnet-4-5');
      expect(models.single.name, 'Claude Sonnet 4.5');
      expect(models.single.contextLength, 200000);
      expect(models.single.supportsTools, isTrue);
    });

    test('cold-location quirk: empty first answer retried once', () async {
      final List<String> urls = <String>[];
      int calls = 0;
      // Maps (NOT pre-encoded strings) — _jsonResponse does the encoding.
      final Map<String, dynamic> emptyBody = <String, dynamic>{
        'data': <dynamic>[],
      };
      final Map<String, dynamic> fullBody = <String, dynamic>{
        'data': <Map<String, dynamic>>[_modelInfo()],
      };
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          urls.add(request.url.toString());
          calls++;
          return _jsonResponse(calls == 1 ? emptyBody : fullBody);
        }),
      );

      // The retry path waits ~1s between attempts — real time in this
      // test, ~1s total.
      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'http://127.0.0.1:4096',
        apiKey: 'secret',
        engine: LlmEngine.opencodeServe,
      );

      expect(models, hasLength(1));
      expect(models.single.id, 'anthropic/claude-sonnet-4-5');
      // TWO GETs to /api/model — the empty first answer was retried once.
      expect(urls, hasLength(2));
      expect(urls, everyElement('http://127.0.0.1:4096/api/model'));
    });

    test('401 becomes the wrong-password exception', () async {
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          return _jsonResponse(
            '{"message":"Authentication required"}',
            status: 401,
          );
        }),
      );

      await expectLater(
        client.fetchModels(
          baseUrl: 'http://127.0.0.1:4096',
          apiKey: 'wrong-password',
          engine: LlmEngine.opencodeServe,
        ),
        throwsA(
          isA<ModelCatalogException>()
              .having(
                (ModelCatalogException e) => e.statusCode,
                'statusCode',
                401,
              )
              .having(
                (ModelCatalogException e) => e.message,
                'message',
                contains('wrong password'),
              ),
        ),
      );
    });
  });

  group('ModelCatalogClient — legacy engine regression guard', () {
    test('engine omitted still GETs /models with Bearer', () async {
      Uri? capturedUrl;
      Map<String, String>? capturedHeaders;
      final ModelCatalogClient client = ModelCatalogClient(
        client: MockClient.streaming((request, bodyStream) async {
          capturedUrl = request.url;
          capturedHeaders = Map<String, String>.from(request.headers);
          return _jsonResponse(<String, dynamic>{
            'data': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'zai/glm-5.3'},
            ],
          });
        }),
      );

      final List<RemoteModel> models = await client.fetchModels(
        baseUrl: 'https://api.inferhub.dev/v1/',
        apiKey: 'sk-airo-test',
      );

      expect(capturedUrl.toString(), 'https://api.inferhub.dev/v1/models');
      expect(capturedHeaders?['Authorization'], 'Bearer sk-airo-test');
      expect(models.single.id, 'zai/glm-5.3');

      // The explicit auto spelling takes the exact same legacy path.
      final List<RemoteModel> again = await client.fetchModels(
        baseUrl: 'https://api.inferhub.dev/v1',
        apiKey: 'sk-airo-test',
        engine: LlmEngine.auto,
      );
      expect(again.single.id, 'zai/glm-5.3');
      expect(capturedUrl.toString(), 'https://api.inferhub.dev/v1/models');
    });
  });

  group('llmClientProvider wiring', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp(
        'zagents_opencode_wiring',
      );
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('opencodeServe picks OpenCodeServeClient, auto does not', () {
      final ProviderContainer opencode = ProviderContainer(
        overrides: testOverrides(
          dir: tempDir,
          settings: AppSettings(engine: LlmEngine.opencodeServe),
        ),
      );
      addTearDown(opencode.dispose);
      expect(opencode.read(llmClientProvider), isA<OpenCodeServeClient>());

      final ProviderContainer legacy = ProviderContainer(
        overrides: testOverrides(dir: tempDir, settings: AppSettings()),
      );
      addTearDown(legacy.dispose);
      expect(legacy.read(llmClientProvider), isA<AgentRouterLlmClient>());
    });
  });

  group('l10n — OpenCode Serve strings', () {
    test('engine label + field hints are present in all three bundles', () {
      for (final AppStrings s in <AppStrings>[
        appStringsFor('en'),
        appStringsFor('id'),
        appStringsFor('es'),
      ]) {
        expect(s.engineOpenCodeServe, 'OpenCode Serve');
        expect(s.opencodePasswordHint, isNotEmpty);
        expect(s.opencodeBaseUrlHint, isNotEmpty);
      }
      // Spot-check the wording the preset editor actually shows.
      expect(
        appStringsFor('en').opencodeBaseUrlHint,
        contains('127.0.0.1:4096'),
      );
      expect(
        appStringsFor('id').opencodePasswordHint,
        contains('OPENCODE_PASSWORD'),
      );
      expect(appStringsFor('es').opencodeBaseUrlHint, contains('4096'));
    });
  });
}
