import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zagents/services/opencode_session_registry.dart';

void main() {
  group('OpenCodeSessionEntry', () {
    test('fromJson ignores unknown extra fields and missing optionals', () {
      final OpenCodeSessionEntry entry = OpenCodeSessionEntry.fromJson(
        <String, dynamic>{
          'sessionId': 'sess_1',
          'createdAtMs': 1234,
          'extra': <String, dynamic>{'nested': true},
        },
      );

      expect(entry.sessionId, 'sess_1');
      expect(entry.providerId, isNull);
      expect(entry.modelId, isNull);
    });

    test('fromJson degrades corrupt field types instead of throwing', () {
      final OpenCodeSessionEntry entry = OpenCodeSessionEntry.fromJson(
        <String, dynamic>{
          'sessionId': 42,
          'providerId': true,
          'modelId': <dynamic>['m'],
        },
      );

      expect(entry.sessionId, isEmpty);
      expect(entry.providerId, isNull);
      expect(entry.modelId, isNull);
    });

    test('toJson omits null optionals and roundtrips the rest', () {
      const OpenCodeSessionEntry entry = OpenCodeSessionEntry(
        sessionId: 'sess_2',
        providerId: 'anthropic',
        modelId: 'claude-sonnet-4',
      );

      expect(entry.toJson(), <String, dynamic>{
        'sessionId': 'sess_2',
        'providerId': 'anthropic',
        'modelId': 'claude-sonnet-4',
      });

      final OpenCodeSessionEntry back = OpenCodeSessionEntry.fromJson(
        entry.toJson(),
      );
      expect(back.sessionId, 'sess_2');
      expect(back.providerId, 'anthropic');
      expect(back.modelId, 'claude-sonnet-4');
    });
  });

  group('OpenCodeSessionRegistry', () {
    test('empty store — find returns null', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      expect(await registry.find('chat-1'), isNull);
    });

    test('save → find roundtrip keeps optional model fields null', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      await registry.save(
        'chat-1',
        const OpenCodeSessionEntry(sessionId: 'sess_abc'),
      );

      final OpenCodeSessionEntry? entry = await registry.find('chat-1');
      expect(entry, isNotNull);
      expect(entry!.sessionId, 'sess_abc');
      expect(entry.providerId, isNull);
      expect(entry.modelId, isNull);
    });

    test('save overwrites the entry stored under the same key', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      await registry.save(
        'chat-1',
        const OpenCodeSessionEntry(
          sessionId: 'sess_old',
          providerId: 'anthropic',
        ),
      );
      await registry.save(
        'chat-1',
        const OpenCodeSessionEntry(sessionId: 'sess_new'),
      );

      final OpenCodeSessionEntry? entry = await registry.find('chat-1');
      expect(entry?.sessionId, 'sess_new');
      expect(entry?.providerId, isNull);
    });

    test('forget removes the entry; an absent key is a no-op', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      await registry.save(
        'chat-1',
        const OpenCodeSessionEntry(sessionId: 'sess_gone'),
      );
      await registry.forget('chat-1');
      expect(await registry.find('chat-1'), isNull);

      await expectLater(registry.forget('never-saved'), completes);
      expect(await registry.find('never-saved'), isNull);
    });

    test('clear wipes every remembered entry', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      await registry.save(
        'chat-1',
        const OpenCodeSessionEntry(sessionId: 's1'),
      );
      await registry.save(
        'chat-2',
        const OpenCodeSessionEntry(sessionId: 's2'),
      );

      await registry.clear();

      expect(await registry.find('chat-1'), isNull);
      expect(await registry.find('chat-2'), isNull);
    });

    test('corrupted stored JSON degrades to an empty registry', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey: '{not json',
      });
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      expect(await registry.find('chat-1'), isNull);
    });

    test('a non-map JSON payload also degrades to an empty registry', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey: '[1,2,3]',
      });
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      expect(await registry.find('chat-1'), isNull);
    });

    test('seeded entry with extra fields loads tolerantly', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey:
            '{"chat-1":{"sessionId":"sess_x",'
            '"createdAtMs":7,"unknown":"ignored"}}',
      });
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      final OpenCodeSessionEntry? entry = await registry.find('chat-1');
      expect(entry?.sessionId, 'sess_x');
      expect(entry?.providerId, isNull);
      expect(entry?.modelId, isNull);
    });

    test('unreadable rows are skipped, readable ones survive', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        OpenCodeSessionRegistry.kPrefsKey:
            '{"ok":{"sessionId":"sess-ok","providerId":"anthropic"},'
            '"bad":"not-a-map","worse":{"sessionId":123}}',
      });
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      final OpenCodeSessionEntry? ok = await registry.find('ok');
      expect(ok?.sessionId, 'sess-ok');
      expect(ok?.providerId, 'anthropic');
      expect(await registry.find('bad'), isNull);
      expect(await registry.find('worse'), isNull);
    });

    test('two conversation keys stay independent', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry registry =
          await OpenCodeSessionRegistry.create();

      await registry.save(
        'chat-a',
        const OpenCodeSessionEntry(sessionId: 'sess_a', providerId: 'a'),
      );
      await registry.save(
        'chat-b',
        const OpenCodeSessionEntry(sessionId: 'sess_b', providerId: 'b'),
      );

      final OpenCodeSessionEntry? a = await registry.find('chat-a');
      final OpenCodeSessionEntry? b = await registry.find('chat-b');
      expect(a?.sessionId, 'sess_a');
      expect(b?.sessionId, 'sess_b');
    });

    test('entries survive a second create() from the same store', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final OpenCodeSessionRegistry first =
          await OpenCodeSessionRegistry.create();
      await first.save(
        'chat-9',
        const OpenCodeSessionEntry(sessionId: 'sess_9', modelId: 'm'),
      );

      // The second registry re-reads the store the first one wrote (the
      // same mock SharedPreferences instance backs both create() calls).
      final OpenCodeSessionRegistry second =
          await OpenCodeSessionRegistry.create();

      final OpenCodeSessionEntry? entry = await second.find('chat-9');
      expect(entry?.sessionId, 'sess_9');
      expect(entry?.modelId, 'm');
    });
  });
}
