/// v1.64.0 — the service-layer seam between the agent tool surface
/// (`browser_live_status` / `browser_live_control` plus the
/// live-context activity hook in [ToolExecutor]) and the UI-side
/// [LiveBrowserController].
///
/// Pure Dart on purpose (no Flutter, no Riverpod, no di.dart import) so
/// [ToolExecutor] can depend on it without dragging the UI graph into
/// the service layer — and so tests can script it with a trivial fake.
/// di.dart wires the real implementation against the controller; the
/// executor treats a null bridge as "live browser UI unavailable in
/// this build".
library;

/// The operations the agent's live-browser tools need, as plain
/// function seams so [ToolExecutor] stays free of Riverpod:
///
/// * [markActive] — an agent operation just targeted the chat's
///   'live' named context. While the screen is closed this hands the
///   wheel to the AI (headless work IS driving), so the user opening the
///   Live Browser lands on a page the agent already drives instead of
///   the control gate refusing it. The AI NEVER opens the screen itself.
/// * [status] — a model-facing snapshot of the live browser session for
///   [sessionId] (screen open?, wheel, headless session existence, last
///   URL, ...).
/// * [control] — take or release the wheel over the live session
///   (`take` = AI mode, `release` = user mode). Works with the screen
///   closed too: the wheel decides who drives the page the user sees
///   when THEY open it.
class LiveBrowserBridge {
  const LiveBrowserBridge({
    required this.markActive,
    required this.status,
    required this.control,
  });

  /// Heads-up that an agent operation is running against the chat's
  /// 'live' context. Best-effort: implementations never throw, and a
  /// failure must never block the operation itself.
  final Future<void> Function(String sessionId) markActive;

  final Future<Map<String, dynamic>> Function(String sessionId) status;

  final Future<Map<String, dynamic>> Function(
    String sessionId, {
    required bool take,
  })
  control;
}
