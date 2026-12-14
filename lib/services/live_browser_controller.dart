import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../di.dart';
import '../l10n/app_strings.dart';
import '../models/models.dart' show AppSettings;
import 'browser_live_engine.dart';
import 'browser_session_isolation.dart';
import 'live_browser_bridge.dart';

/// Who drives the live browser right now (v1.54.0).
///
/// * [user] — the control gate is ON: the engine refuses agent operations
///   on the live context (they come back as tool errors the model can
///   relay), so the user's manual browsing is never fought over.
/// * [agent] — the gate is OPEN: agent browser tool calls with
///   `context: "live"` act on the page the user is watching.
enum LiveBrowserMode { user, agent }

/// v1.63.0 — a pending programmatic open of the Live Browser screen,
/// emitted by [LiveBrowserController.requestOpen] and consumed by the
/// HomeShell listener, which pushes the route. Lives in a provider
/// (not inside the controller state) so the shell can `ref.listen` to
/// exactly this event without rebuilding on every controller emission.
class LiveBrowserOpenRequest {
  const LiveBrowserOpenRequest({
    required this.sessionId,
    required this.seq,
    this.url,
    required this.takeControl,
  });

  /// Chat session the screen must attach to.
  final String sessionId;

  /// Optional first page to load (beats the hibernated lastUrl).
  final String? url;

  /// Whether the open also hands the wheel to the AI (mode agent).
  final bool takeControl;

  /// Monotonic sequence number: a newer request supersedes (and fails)
  /// the waiter of an older one.
  final int seq;
}

/// The pending (or last) programmatic open request — null when the
/// shell has consumed it. A StateProvider (not controller state) so the
/// shell's `ref.listen` fires exactly once per request.
final liveBrowserOpenRequestProvider = StateProvider<LiveBrowserOpenRequest?>(
  (ref) => null,
);

/// Immutable state of [LiveBrowserController].
class LiveBrowserState {
  const LiveBrowserState({
    this.mode = LiveBrowserMode.user,
    this.sessionId,
    this.attached = false,
    this.initialUrl = '',
    this.attachError = '',
    this.requestedUrl = '',
  });

  /// Who drives: user (gate ON) or agent (gate open).
  final LiveBrowserMode mode;

  /// Owning chat session of the 'live' context (null while detached).
  final String? sessionId;

  /// Whether the engine is currently attached as the 'live' context of
  /// [sessionId].
  final bool attached;

  /// Restored hibernation lastUrl — the visible WebView's first load
  /// (empty when the previous session parked on a non-http page).
  final String initialUrl;

  /// Non-empty when the attach failed; the screen renders the retry card.
  final String attachError;

  /// v1.63.0 — the first page a programmatic open ([LiveBrowserController
  /// .requestOpen]) asked the screen to load; beats the restored
  /// [initialUrl] exactly once. Cleared by [LiveBrowserController.detach]
  /// (a later manual reopen restores the hibernated page instead).
  final String requestedUrl;

  LiveBrowserState copyWith({
    LiveBrowserMode? mode,
    String? sessionId,
    bool? attached,
    String? initialUrl,
    String? attachError,
    String? requestedUrl,
  }) => LiveBrowserState(
    mode: mode ?? this.mode,
    sessionId: sessionId ?? this.sessionId,
    attached: attached ?? this.attached,
    initialUrl: initialUrl ?? this.initialUrl,
    attachError: attachError ?? this.attachError,
    requestedUrl: requestedUrl ?? this.requestedUrl,
  );
}

/// v1.54.0 — the Live Browser controller.
///
/// Owns the 'live' named browser context of the ACTIVE chat: while the
/// screen is open, the context's engine is the user-visible InAppWebView
/// ([ContextualBrowserAutomation.attachExternalContext] with a
/// [LiveBrowserEngine]); agent browser tool calls with `context: "live"`
/// then act on the page the user is watching. The mode switch decides who
/// drives: in user mode the engine's control gate refuses agent ops (they
/// come back as tool errors the model can relay); in agent mode the gate
/// is open and the prompt bar sends the page into the chat through
/// [ChatController.sendToSession]. Closing the screen detaches: the
/// contextual engine captures + hibernates the live context (registry row
/// kept), so the next open restores the last page.
///
/// v1.63.0 — the AI-controlled live browser: [requestOpen] lets the agent
/// (the `browser_live_open` tool) open the screen FOR the user, take the
/// wheel and pick the first page — emitting a [LiveBrowserOpenRequest]
/// the HomeShell listener turns into a route push — while
/// [describeForModel] / [controlForModel] back the `browser_live_status`
/// / `browser_live_control` tools. di.dart adapts all three onto the
/// UI-free [LiveBrowserBridge] the tool executor depends on.
class LiveBrowserController extends Notifier<LiveBrowserState> {
  /// The visible WebView's controller, completed by the screen's
  /// [onWebViewCreated]. Recreated on every attach; handed to the engine
  /// as its controller seam.
  Completer<InAppWebViewController>? _controllerCompleter;

  /// Guards against a concurrent duplicate attach (initState + retry).
  bool _attaching = false;

  /// v1.63.0 — waiter of the in-flight programmatic open (the future
  /// `requestOpen` hands to the bridge), if any.
  Completer<LiveBrowserOpenOutcome>? _openCompleter;

  /// v1.63.0 — the session the in-flight open waits for: an attach of a
  /// DIFFERENT session (the user manually opened the browser from
  /// another chat) must not resolve it.
  String? _openRequestSessionId;

  /// v1.63.0 — monotonic sequence of programmatic open requests.
  int _openSeq = 0;

  /// v1.63.0 — the mode before the in-flight open request flipped it,
  /// restored when that request fails so a timed-out AI open does not
  /// silently strand the next manual open in AI mode.
  LiveBrowserMode? _modeBeforeOpenRequest;

  @override
  LiveBrowserState build() => const LiveBrowserState();

  /// The controller seam handed to the engine: awaits the visible
  /// WebView's controller (see [onWebViewCreated]).
  Future<InAppWebViewController> _controller() {
    final Completer<InAppWebViewController> completer = _controllerCompleter ??=
        Completer<InAppWebViewController>();
    return completer.future;
  }

  /// Attaches the visible-WebView engine as the 'live' named context of
  /// [sessionId], restoring the hibernated last page (if any) as
  /// [LiveBrowserState.initialUrl]. Never throws: failures land in
  /// [LiveBrowserState.attachError] and the screen offers a retry.
  Future<void> attach(String sessionId) async {
    if (_attaching || (state.attached && state.sessionId == sessionId)) {
      return;
    }
    // Defense: the live browser needs the multi-context engine's external
    // attach/detach API. di.dart always wires the contextual one; anything
    // else (a test double, a future wiring change) degrades to a clear
    // error instead of a crash.
    final dynamic raw = ref.read(browserAutomationProvider);
    if (raw is! ContextualBrowserAutomation) {
      state = state.copyWith(
        sessionId: sessionId,
        attachError: 'live browser needs the multi-context engine',
      );
      return;
    }
    final ContextualBrowserAutomation automation = raw;
    _attaching = true;
    _controllerCompleter = Completer<InAppWebViewController>();
    try {
      final LiveBrowserEngine engine = LiveBrowserEngine(
        control: () => state.mode == LiveBrowserMode.user,
        controller: _controller,
        pickUserAgent: () {
          final AppSettings settings = ref.read(settingsProvider);
          return ref.read(userAgentManagerProvider).resolve(settings.uaMode);
        },
      );
      final Map<String, dynamic> info = await automation.attachExternalContext(
        name: 'live',
        sessionId: sessionId,
        engine: engine,
      );
      final String lastUrl = (info['lastUrl'] as String?) ?? '';
      state = state.copyWith(
        attached: true,
        sessionId: sessionId,
        // Only a real web page is worth restoring; about:blank and
        // half-written internal URLs start the fresh blank page instead.
        initialUrl:
            (lastUrl.startsWith('http://') || lastUrl.startsWith('https://'))
            ? lastUrl
            : '',
        attachError: '',
      );
      // v1.63.0 — the screen the AI asked for is up and attached: the
      // pending open waiter (if any) resolves with success.
      _resolveOpenWaiter(
        const LiveBrowserOpenOutcome(ok: true),
        onlyForSession: sessionId,
      );
    } catch (e) {
      state = state.copyWith(
        sessionId: sessionId,
        attachError: 'live browser attach failed: $e',
      );
      // v1.63.0 — a programmatic open that landed on a failed attach
      // must resolve (failed) instead of waiting for its timeout.
      _resolveOpenWaiter(
        LiveBrowserOpenOutcome(
          ok: false,
          error: 'live browser attach failed: $e',
        ),
        onlyForSession: sessionId,
      );
    } finally {
      _attaching = false;
    }
  }

  /// Switches who drives. The engine's control gate reads the state live,
  /// so this single assignment opens/closes the gate for agent operations
  /// on the 'live' context.
  void setMode(LiveBrowserMode mode) {
    if (state.mode == mode) return;
    state = state.copyWith(mode: mode);
  }

  // -- v1.63.0: the AI-controlled live browser -------------------------------

  /// `browser_live_open` — opens the visible Live Browser screen on the
  /// user's device, attached to [sessionId], and (with [takeControl],
  /// the default) hands the wheel to the AI so every subsequent browser
  /// tool call with `context: "live"` acts on the page the user watches.
  ///
  /// Flow: while the screen is already attached to THIS session the open
  /// is a no-push (it only re-applies control and reports [alreadyOpen]);
  /// otherwise the request is emitted through
  /// [liveBrowserOpenRequestProvider] for the HomeShell listener, which
  /// pushes the route, and the returned future resolves when the screen
  /// has attached (or honestly failed / timed out — the shell may be
  /// missing, e.g. behind the lock gate, in a broken preview or under a
  /// test harness). A newer request supersedes the older waiter.
  Future<LiveBrowserOpenOutcome> requestOpen(
    String sessionId, {
    String? url,
    bool takeControl = true,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (sessionId.isEmpty) {
      return const LiveBrowserOpenOutcome(
        ok: false,
        error: 'no chat session is bound to this call',
      );
    }
    if (state.attached) {
      if (state.sessionId == sessionId) {
        if (takeControl) setMode(LiveBrowserMode.agent);
        return const LiveBrowserOpenOutcome(ok: true, alreadyOpen: true);
      }
      return const LiveBrowserOpenOutcome(
        ok: false,
        error:
            'the Live Browser is currently attached to another chat — '
            'close its screen there first',
      );
    }
    // A newer request supersedes the in-flight one before anything else.
    _failOpenWaiter('superseded by a newer open request');
    final String trimmedUrl = (url ?? '').trim();
    final LiveBrowserMode modeBefore = state.mode;
    state = state.copyWith(
      requestedUrl: trimmedUrl,
      mode: takeControl ? LiveBrowserMode.agent : state.mode,
    );
    _openCompleter = Completer<LiveBrowserOpenOutcome>();
    _openRequestSessionId = sessionId;
    _modeBeforeOpenRequest = modeBefore;
    ref
        .read(liveBrowserOpenRequestProvider.notifier)
        .state = LiveBrowserOpenRequest(
      sessionId: sessionId,
      seq: ++_openSeq,
      url: trimmedUrl.isEmpty ? null : trimmedUrl,
      takeControl: takeControl,
    );
    try {
      return await _openCompleter!.future.timeout(timeout);
    } on TimeoutException {
      _failOpenWaiter('open request timed out');
      return const LiveBrowserOpenOutcome(
        ok: false,
        error:
            'the Live Browser screen did not open in time (the app may be '
            'locked or its UI unavailable) — continue with the headless '
            'default context instead',
      );
    }
  }

  /// Resolves the pending open waiter with [outcome] and forgets it —
  /// UNLESS [onlyForSession] names a session other than the one the
  /// request waits for (an attach of a different chat must not resolve
  /// it; the waiter then dies by timeout or by [detach]). A FAILED
  /// open also restores the mode the request had flipped, so a
  /// timed-out AI open does not silently strand the next manual open
  /// in AI mode.
  void _resolveOpenWaiter(
    LiveBrowserOpenOutcome outcome, {
    String? onlyForSession,
  }) {
    final Completer<LiveBrowserOpenOutcome>? completer = _openCompleter;
    if (completer == null || completer.isCompleted) return;
    if (onlyForSession != null &&
        _openRequestSessionId != null &&
        _openRequestSessionId != onlyForSession) {
      return;
    }
    _openCompleter = null;
    _openRequestSessionId = null;
    final LiveBrowserMode? restore = _modeBeforeOpenRequest;
    _modeBeforeOpenRequest = null;
    if (!outcome.ok &&
        restore != null &&
        state.mode == LiveBrowserMode.agent &&
        restore != LiveBrowserMode.agent) {
      // The failed open had flipped the wheel to the AI — put it back so
      // the next manual open keeps the user in the driver seat.
      state = state.copyWith(mode: restore);
    }
    completer.complete(outcome);
  }

  /// Fails the pending open waiter with [reason] (superseded, closed
  /// before attached, ...) and restores the pre-request mode.
  void _failOpenWaiter(String reason) {
    _resolveOpenWaiter(LiveBrowserOpenOutcome(ok: false, error: reason));
  }

  /// `browser_live_status` — the model-facing snapshot of the live
  /// browser for [sessionId]: attached?, driver mode, owning session,
  /// the live context's last URL (registry row / hibernation file) and
  /// what a live operation would do right now.
  Future<Map<String, dynamic>> describeForModel(String sessionId) async {
    final Map<String, dynamic> out = <String, dynamic>{
      'open': state.attached,
      'session': state.sessionId,
      'mode': state.attached
          ? (state.mode == LiveBrowserMode.agent ? 'agent' : 'user')
          : 'closed',
    };
    final dynamic raw = ref.read(browserAutomationProvider);
    if (raw is ContextualBrowserAutomation) {
      try {
        final Map<String, dynamic>? info = await raw.contextInfo(
          'live',
          sessionId: sessionId,
        );
        if (info != null) {
          out['last_url'] = info['lastUrl'] ?? '';
          out['origin_count'] = info['originCount'] ?? 0;
        }
      } catch (_) {
        // The live context was never created in this chat — no row.
      }
    }
    out['hint'] = state.attached
        ? (state.mode == LiveBrowserMode.agent
              ? 'the AI drives the visible page — pass context: "live" to '
                    'browser tools so the user watches'
              : 'the user is driving — live agent operations are refused; '
                    'call browser_live_control action:"take" to take the wheel')
        : 'the screen is closed — operations on context "live" run '
              'headless (invisible); call browser_live_open to show the '
              'user';
    return out;
  }

  /// `browser_live_control` — takes or releases the wheel over the
  /// visible page. Model-facing English result map (the executor JSON-
  /// encodes it for the LLM).
  Future<Map<String, dynamic>> controlForModel(
    String sessionId, {
    required bool take,
  }) async {
    if (!state.attached || sessionId.isEmpty || state.sessionId != sessionId) {
      return <String, dynamic>{
        'ok': false,
        'error': state.attached && state.sessionId != sessionId
            ? 'the Live Browser is not attached to this chat session'
            : 'the Live Browser screen is not open — call browser_live_open '
                  'first',
      };
    }
    setMode(take ? LiveBrowserMode.agent : LiveBrowserMode.user);
    return <String, dynamic>{
      'ok': true,
      'mode': take ? 'agent' : 'user',
      'hint': take
          ? 'you drive the visible page — pass context: "live" to your '
                'browser tools so the user watches'
          : 'the user is back in control — live agent operations are '
                'refused until you take the wheel again',
    };
  }

  /// Completes the engine's controller seam with the real WebView
  /// controller (called by the screen's onWebViewCreated).
  void onWebViewCreated(InAppWebViewController controller) {
    final Completer<InAppWebViewController> completer = _controllerCompleter ??=
        Completer<InAppWebViewController>();
    if (!completer.isCompleted) {
      completer.complete(controller);
    }
  }

  /// Detaches the 'live' context on screen close: the contextual engine
  /// captures + hibernates the visible WebView's state (registry row
  /// kept, so the next open restores it) and a straggler engine op that
  /// never saw a controller fails fast instead of hanging.
  ///
  /// Best-effort and never throws — a pop must always complete. Idempotent:
  /// the state flips to detached synchronously, so a second back press
  /// cannot run a second teardown.
  Future<void> detach(String currentUrl) async {
    if (!state.attached) return;
    final String? sessionId = state.sessionId;
    // Claim synchronously (double-pop guard) BEFORE any await. The fresh
    // state also drops requestedUrl: a later manual reopen restores the
    // hibernated page instead of re-running a stale AI open.
    state = LiveBrowserState(mode: state.mode);
    // v1.63.0 — a programmatic open still waiting for its screen dies
    // here (the route went away before the attach completed).
    _failOpenWaiter('the live browser screen closed before the open completed');
    // No WebView was ever created (preview seam / failed creation): there
    // is nothing to capture from, so anything parked on the controller
    // seam — including the capture inside detachExternalContext — must
    // fail fast instead of waiting forever.
    final Completer<InAppWebViewController>? completer = _controllerCompleter;
    _controllerCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(
        StateError('the live browser WebView is no longer available'),
      );
      // A straggler parked on the seam still sees the error; when NOBODY
      // is parked the .ignore() listener keeps it from surfacing as an
      // unhandled async error in the zone.
      completer.future.ignore();
    }
    if (sessionId == null) return;
    final dynamic raw = ref.read(browserAutomationProvider);
    if (raw is! ContextualBrowserAutomation) return;
    final ContextualBrowserAutomation automation = raw;
    final String trimmed = currentUrl.trim();
    try {
      await automation.detachExternalContext(
        name: 'live',
        sessionId: sessionId,
        lastUrl: trimmed.isEmpty ? null : trimmed,
      );
    } catch (_) {
      // Best-effort hibernation: a failed snapshot degrades to a fresh
      // 'live' context on the next open, never a stuck pop.
    }
  }

  /// Hands the current page + [prompt] to the owning chat through
  /// [ChatController.sendToSession] (exactly like a typed message, but
  /// pre-faced with the live-browser handover instructions).
  ///
  /// Returns null on success, or a LOCALIZED user-facing message built
  /// from sendToSession's English refusal (see [refusalMessage]).
  Future<String?> handToAgent(
    String prompt, {
    required String url,
    required String title,
  }) async {
    final AppStrings strings = appStringsFor(
      ref.read(settingsProvider).languageCode,
    );
    final String trimmed = prompt.trim();
    final String? sessionId = state.sessionId;
    if (sessionId == null || trimmed.isEmpty) {
      return refusalMessage(strings, 'empty prompt');
    }
    final String message = buildLiveHandoverMessage(url, title, trimmed);
    final String? refusal = await ref
        .read(chatControllerProvider.notifier)
        .sendToSession(sessionId, message);
    if (refusal == null) return null;
    return refusalMessage(strings, refusal);
  }

  /// The chat message the prompt bar sends: page context + the
  /// instruction to drive the NAMED browser context "live" (so the agent's
  /// browser tool calls act on the page the user is watching), then the
  /// user's prompt. English on purpose — it is model-facing, not
  /// user-facing.
  @visibleForTesting
  static String buildLiveHandoverMessage(
    String url,
    String title,
    String prompt,
  ) {
    final String label = title.trim().isEmpty ? url : title.trim();
    return '[live browser | $label]\n'
        'Page: $url\n'
        'Drive the named browser context "live" (pass context: "live" to '
        'your browser tools) so I can watch your actions on my screen.'
        '\n\n'
        '${prompt.trim()}';
  }

  /// Maps sendToSession's English refusal reasons onto the localized
  /// live-browser strings; unknown reasons get the generic message with
  /// the raw detail appended.
  @visibleForTesting
  static String refusalMessage(AppStrings strings, String refusal) {
    switch (refusal) {
      case 'chat busy':
        return strings.liveBrowserRefusalBusy;
      case 'missing API key':
        return strings.liveBrowserRefusalNoKey;
      case 'model not set':
        return strings.liveBrowserRefusalNoModel;
      case 'chat waiting for module setup':
        return strings.liveBrowserRefusalSetup;
      case 'chat not found':
        return strings.liveBrowserRefusalNotFound;
      case 'empty prompt':
      case 'app shutting down':
        return strings.liveBrowserRefusalGeneric;
      default:
        return '${strings.liveBrowserRefusalGeneric} ($refusal)';
    }
  }

  /// The controller seam's future as handed to the engine — visible for
  /// tests so the fail-fast contract of [detach] can be pinned without a
  /// platform WebView.
  @visibleForTesting
  Future<InAppWebViewController>? get debugControllerFuture =>
      _controllerCompleter?.future;
}

/// App-lifetime state + controller of the Live Browser screen.
final liveBrowserProvider =
    NotifierProvider<LiveBrowserController, LiveBrowserState>(
      LiveBrowserController.new,
    );
