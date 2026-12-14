/// v1.63.0 — the service-layer seam between the agent tool surface
/// (`browser_live_open` / `browser_live_status` / `browser_live_control`
/// in [ToolExecutor]) and the UI-side [LiveBrowserController].
///
/// Pure Dart on purpose (no Flutter, no Riverpod, no di.dart import) so
/// [ToolExecutor] can depend on it without dragging the UI graph into
/// the service layer — and so tests can script it with a trivial fake.
/// di.dart wires the real implementation against the controller; the
/// executor treats a null bridge as "live browser UI unavailable in
/// this build".
library;

/// Outcome of a programmatic open request ([LiveBrowserController
/// .requestOpen], surfaced to the model by `browser_live_open`).
///
/// The strings are model-facing English on purpose (the model reads
/// them, not the user).
class LiveBrowserOpenOutcome {
  const LiveBrowserOpenOutcome({
    required this.ok,
    this.alreadyOpen = false,
    this.error,
  });

  /// True when the visible Live Browser screen is (now) open and
  /// attached to the requesting chat session.
  final bool ok;

  /// True when the screen was ALREADY attached to this session (no
  /// route push was needed — the request just (re)applied control).
  final bool alreadyOpen;

  /// English, model-facing reason when [ok] is false.
  final String? error;
}

/// The three operations the agent's live-browser tools need, as plain
/// function seams so [ToolExecutor] stays free of Riverpod:
///
/// * [open] — open (and hand control over) the visible Live Browser
///   screen for [sessionId], optionally loading [url] as the first
///   page. Resolves only once the screen is attached (or with an
///   honest error).
/// * [status] — a model-facing snapshot of the live browser state for
///   [sessionId] (attached?, driver mode, last URL, ...).
/// * [control] — take or release the wheel over the visible page
///   (`take` = AI mode, `release` = user mode).
class LiveBrowserBridge {
  const LiveBrowserBridge({
    required this.open,
    required this.status,
    required this.control,
  });

  final Future<LiveBrowserOpenOutcome> Function(
    String sessionId, {
    String? url,
    bool takeControl,
  })
  open;

  final Future<Map<String, dynamic>> Function(String sessionId) status;

  final Future<Map<String, dynamic>> Function(
    String sessionId, {
    required bool take,
  })
  control;
}
