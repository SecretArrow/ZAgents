import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/browser_automation.dart';
import 'package:zagents/services/browser_session_isolation.dart';
import 'package:zagents/services/tool_executor.dart';

import '../support/test_doubles.dart';

/// Cookie gateway double recording every mutation (copied per the
/// browser_contexts_test.dart file convention).
class _Jar implements CookieGateway {
  final Map<String, Map<String, String>> jar = <String, Map<String, String>>{};

  @override
  Future<Map<String, String>> readForUrl(String url) async =>
      Map<String, String>.of(jar[url] ?? const <String, String>{});

  @override
  Future<void> clearAll() async => jar.clear();

  @override
  Future<void> writeForUrl(String url, Map<String, String> cookies) async =>
      jar.putIfAbsent(url, () => <String, String>{}).addAll(cookies);

  @override
  Future<void> deleteForUrl(String url, {Set<String>? names}) async {
    final Map<String, String>? bucket = jar[url];
    if (bucket == null) return;
    if (names == null) {
      jar.remove(url);
    } else {
      bucket.removeWhere((String name, _) => names.contains(name));
    }
  }
}

/// Inner engine double: one instance per slot (copied per the
/// browser_contexts_test.dart file convention).
class _FakeEngine implements BrowserAutomation {
  _FakeEngine(this.shared) {
    shared.created.add(this);
  }

  final _Shared shared;
  final List<String> calls = <String>[];
  bool disposed = false;
  String pageUrl = 'about:blank';

  @override
  Future<BrowserPageInfo> navigate(
    String url, {
    Duration timeout = const Duration(seconds: 25),
    String? sessionId,
  }) async {
    calls.add('navigate:$url');
    pageUrl = url;
    return BrowserPageInfo(url: url, title: 'T', text: 'body');
  }

  @override
  Future<Map<String, dynamic>> click({
    String? selector,
    String? text,
    String? sessionId,
  }) async {
    calls.add('click:${text ?? selector}');
    return <String, dynamic>{'ok': true, 'clicked': text ?? selector ?? ''};
  }

  @override
  Future<Map<String, dynamic>> type(
    String text, {
    String? selector,
    bool clear = true,
    String? sessionId,
  }) async => <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> scroll({
    String direction = 'down',
    int amount = 800,
    String? sessionId,
  }) async => <String, dynamic>{'ok': true};

  @override
  Future<String?> screenshot({
    required String saveDir,
    String? sessionId,
  }) async => null;

  @override
  Future<String> extractText({int maxLength = 8000, String? sessionId}) async {
    calls.add('extract');
    return 'body';
  }

  @override
  Future<String> runJs(String code, {String? sessionId}) async {
    calls.add('runJs');
    return 'null';
  }

  @override
  Future<void> purgeSiteData() async => calls.add('purge');

  @override
  Future<String> reconcileOriginStorage(String payloadJson) async =>
      'reconciled';

  @override
  Future<void> resetSession() async {}

  @override
  BrowserAutomation withContext(String contextId) => this;

  @override
  void dispose() {
    disposed = true;
    shared.disposedEngines.add(this);
  }
}

class _Shared {
  final List<_FakeEngine> created = <_FakeEngine>[];
  final List<_FakeEngine> disposedEngines = <_FakeEngine>[];
  late _Jar cookies;
}

class _Harness {
  _Harness(this.store) {
    shared.cookies = _Jar();
    manager = ContextualBrowserAutomation(
      makeInner: () => _FakeEngine(shared),
      store: store,
      cookies: shared.cookies,
      maxContexts: 4,
    );
  }

  final _Shared shared = _Shared();
  final BrowserStateStore store;
  late final ContextualBrowserAutomation manager;

  _FakeEngine engine(int n) => shared.created[n];
}

BrowserStateStore _store(Directory temp) => BrowserStateStore(
  rootFor: (String? sessionId) async {
    if (sessionId == null) return temp;
    return Directory('${temp.path}${Platform.pathSeparator}$sessionId');
  },
);

/// v1.67.0 — the chat's DEFAULT browsing surface is the live session.
///
/// The agent's interactive browser calls WITHOUT an explicit "context"
/// used to land in an anonymous per-chat slot the Live Browser screen
/// never showed — the user opened the screen to a blank page while the
/// AI browsed invisibly. These tests pin the new contract: no context +
/// a calling chat session = the chat's 'live' named context (the one
/// the Live Browser screen attaches to), and everything that pins a
/// context of its own (explicit names, subagent workers, session-less
/// callers, single-engine builds) keeps its old routing.
void main() {
  late Directory temp;
  late Directory workspace;
  late _Harness h;
  late ToolExecutor executor;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('live_default_ctx');
    workspace = await Directory.systemTemp.createTemp('live_default_ctx_ws');
    h = _Harness(_store(temp));
    executor = ToolExecutor(
      browser: h.manager,
      resolveBaseDir: (_) async => workspace,
      isAutomationEnabled: () => true,
    );
  });

  tearDown(() async {
    h.manager.dispose();
    if (await temp.exists()) await temp.delete(recursive: true);
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  test(
    'navigate without a context routes into the chat\'s LIVE session',
    () async {
      final ToolResult nav = await executor.execute(
        'browser_navigate',
        <String, dynamic>{'url': 'https://example.test/'},
        sessionId: 'chat-1',
      );
      expect(nav.ok, isTrue);
      // Exactly ONE engine booted — the auto-provisioned live slot.
      expect(h.shared.created, hasLength(1));
      expect(h.engine(0).pageUrl, 'https://example.test/');
      // The 'live' registry row exists and carries the visit…
      final Map<String, dynamic>? info = await h.manager.contextInfo(
        'live',
        sessionId: 'chat-1',
      );
      expect(info, isNotNull);
      expect(info!['lastUrl'], 'https://example.test/');
      // …so the Live Browser screen the user opens restores THIS page
      // instead of a blank one.
    },
  );

  test('the live default is per-chat: other chats get their own row', () async {
    await executor.execute('browser_navigate', <String, dynamic>{
      'url': 'https://a.test/',
    }, sessionId: 'chat-1');
    await executor.execute('browser_navigate', <String, dynamic>{
      'url': 'https://b.test/',
    }, sessionId: 'chat-2');
    final Map<String, dynamic>? first = await h.manager.contextInfo(
      'live',
      sessionId: 'chat-1',
    );
    final Map<String, dynamic>? second = await h.manager.contextInfo(
      'live',
      sessionId: 'chat-2',
    );
    expect(first!['lastUrl'], 'https://a.test/');
    expect(second!['lastUrl'], 'https://b.test/');
  });

  test('an explicit context still wins over the live default', () async {
    await executor.execute('browser_context_create', <String, dynamic>{
      'name': 'work',
    }, sessionId: 'chat-1');
    final ToolResult nav = await executor.execute(
      'browser_navigate',
      <String, dynamic>{'url': 'https://work.test/', 'context': 'work'},
      sessionId: 'chat-1',
    );
    expect(nav.ok, isTrue);
    // The named 'work' row carries the visit…
    final Map<String, dynamic>? work = await h.manager.contextInfo(
      'work',
      sessionId: 'chat-1',
    );
    expect(work!['lastUrl'], 'https://work.test/');
    // …and the live row was NEVER created.
    final Map<String, dynamic>? live = await h.manager.contextInfo(
      'live',
      sessionId: 'chat-1',
    );
    expect(live, isNull);
  });

  test(
    'subagent pins keep their own context — never the live session',
    () async {
      final ToolResult nav = await executor.execute(
        'browser_navigate',
        <String, dynamic>{'url': 'https://fan.test/'},
        sessionId: 'chat-1',
        browserContext: 'worker-1',
      );
      expect(nav.ok, isTrue);
      final Map<String, dynamic>? live = await h.manager.contextInfo(
        'live',
        sessionId: 'chat-1',
      );
      expect(live, isNull);
    },
  );

  test(
    'session-less callers keep the legacy routing (no live default)',
    () async {
      final ToolResult nav = await executor.execute(
        'browser_navigate',
        <String, dynamic>{'url': 'https://legacy.test/'},
      );
      expect(nav.ok, isTrue);
      final Map<String, dynamic>? live = await h.manager.contextInfo(
        'live',
        sessionId: 'chat-1',
      );
      expect(live, isNull);
    },
  );

  test(
    'run_js / browser_click follow the same live default as navigate',
    () async {
      final ToolResult runJs = await executor.execute(
        'run_js',
        <String, dynamic>{'code': '1'},
        sessionId: 'chat-1',
      );
      expect(runJs.ok, isTrue);
      // The SAME live engine served the call — no second slot booted.
      expect(h.shared.created, hasLength(1));
      expect(h.engine(0).calls, contains('runJs'));
    },
  );

  test(
    'single-engine builds keep the plain default routing (no crash)',
    () async {
      final ToolExecutor single = ToolExecutor(
        browser: ScriptedBrowserAutomation(workspace.path),
        resolveBaseDir: (_) async => workspace,
        isAutomationEnabled: () => true,
      );
      final ToolResult nav = await single.execute(
        'browser_navigate',
        <String, dynamic>{'url': 'https://plain.test/'},
        sessionId: 'chat-1',
      );
      expect(nav.ok, isTrue);
    },
  );
}
