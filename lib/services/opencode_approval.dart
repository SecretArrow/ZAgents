/// v1.57.0 — approval protocol detector for OpenCode Serve EXECUTION
/// mode: PURE parsing of the ZAGENTS marker protocol.
library;

///
/// The task runner PREPENDS [openCodeTaskProtocolHeader] to every
/// objective so the executing agent knows the protocol, then scans each
/// assistant reply with the detect functions here to drive the task
/// lifecycle: a complete marker finishes the run, a blocked marker
/// parks it, an approval marker hands the decision to the user, and
/// every artifacts line contributes file paths to the record.
///
/// Nothing here does I/O, holds state or throws: every function is a
/// pure mapping from assistant text to decoded protocol values, safe
/// to call on any partial output.
///
/// Shared detector semantics (v1.57.0 design):
/// - LINE-based and CASE-SENSITIVE: the marker must appear verbatim,
///   so a lowercase `zagents-complete:` is deliberately ignored — it is
///   not the protocol.
/// - The WHOLE text is scanned line by line and the FIRST line that
///   carries the marker wins; a malformed first occurrence degrades to
///   null instead of falling through to a later, nicer-looking line.
/// - The marker may sit anywhere on its line — leading prose before
///   the marker is ignored, and only the remainder of THAT line is
///   payload.

import 'opencode_task_model.dart';

/// Wire marker of a consequential-action approval request — the single
/// source of truth for the detector and the protocol header alike.
const String kOpenCodeApprovalMarker = 'ZAGENTS-APPROVAL:';

/// Wire marker of a verified, successful end of the run.
const String kOpenCodeCompleteMarker = 'ZAGENTS-COMPLETE:';

/// Wire marker of a genuine blocker that ends the run.
const String kOpenCodeBlockedMarker = 'ZAGENTS-BLOCKED:';

/// Wire marker of a comma-separated list of artifact paths.
const String kOpenCodeArtifactsMarker = 'ZAGENTS-ARTIFACTS:';

/// Parses the first `ZAGENTS-APPROVAL: <action> | <consequences>` line
/// of [assistantText] into an [OpenCodeApprovalRequest].
///
/// Action and consequences are the segments around the FIRST `|` after
/// the marker, both trimmed, and BOTH must be non-empty. A malformed
/// request — no pipe, an empty action or empty consequences — degrades
/// to null; the parser never throws on whatever the agent wrote.
OpenCodeApprovalRequest? detectOpenCodeApprovalRequest(String assistantText) {
  for (final String line in assistantText.split('\n')) {
    final int at = line.indexOf(kOpenCodeApprovalMarker);
    if (at < 0) continue;
    final String rest = line.substring(at + kOpenCodeApprovalMarker.length);
    final int pipeAt = rest.indexOf('|');
    if (pipeAt < 0) return null;
    final String proposedAction = rest.substring(0, pipeAt).trim();
    final String statedConsequences = rest.substring(pipeAt + 1).trim();
    if (proposedAction.isEmpty || statedConsequences.isEmpty) return null;
    return OpenCodeApprovalRequest(
      action: proposedAction,
      consequences: statedConsequences,
    );
  }
  return null;
}

/// Reads the payload of the first `ZAGENTS-COMPLETE:` line of [text]:
/// whatever follows the marker on the SAME line, trimmed. Null when the
/// marker is absent or its payload is empty after the trim — the run is
/// not verifiably over in either case.
String? detectOpenCodeCompletion(String text) =>
    _payloadAfterFirstMarker(text, kOpenCodeCompleteMarker);

/// Reads the payload of the first `ZAGENTS-BLOCKED:` line of [text] —
/// the genuine blocker, in the agent's own words. Same rules as
/// [detectOpenCodeCompletion].
String? detectOpenCodeBlocked(String text) =>
    _payloadAfterFirstMarker(text, kOpenCodeBlockedMarker);

/// Shared payload reader for the single-value markers: the text after
/// [marker] on the first line that carries it, trimmed. Null when the
/// marker is absent or the payload is empty after the trim.
String? _payloadAfterFirstMarker(String text, String marker) {
  for (final String line in text.split('\n')) {
    final int at = line.indexOf(marker);
    if (at < 0) continue;
    final String payload = line.substring(at + marker.length).trim();
    if (payload.isEmpty) return null;
    return payload;
  }
  return null;
}

/// Collects the artifact paths of EVERY `ZAGENTS-ARTIFACTS:` line of
/// [text]: each line's remainder is split on commas, every token is
/// trimmed, empty tokens are dropped and duplicates collapse to their
/// first position (order preserved). A fresh list on every call —
/// empty when the text carries no marker line.
List<String> detectOpenCodeArtifacts(String text) {
  final List<String> paths = <String>[];
  for (final String line in text.split('\n')) {
    final int at = line.indexOf(kOpenCodeArtifactsMarker);
    if (at < 0) continue;
    final String rest = line.substring(at + kOpenCodeArtifactsMarker.length);
    for (final String token in rest.split(',')) {
      final String path = token.trim();
      if (path.isNotEmpty && !paths.contains(path)) paths.add(path);
    }
  }
  return paths;
}

/// The consequential categories this approval gate exists for (v1.57.0
/// feature spec). [openCodeTaskProtocolHeader] enumerates them verbatim
/// so the executing agent knows exactly when to STOP and ask.
const List<String> kOpenCodeApprovalCategories = <String>[
  'sending email or external messages',
  'publishing or submitting content to external platforms',
  'financial transactions or fund transfers',
  'purchasing products or services',
  'deleting important files, databases, or user data',
  'canceling paid subscriptions',
  'modifying or canceling meetings with other participants',
  'changing security settings, access controls, or sensitive configuration',
  'destructive or irreversible operations',
];

/// Fixed top of [openCodeTaskProtocolHeader] — everything above the
/// category bullets.
const String _protocolHead = '''
ZAGENTS EXECUTION PROTOCOL — v1.57.0

You are executing a delegated objective inside a connected environment.
Work autonomously with its tools: actually DO the work and verify the
real result before claiming success. Never claim a task is complete
unless you verified the actual result yourself.

End your FINAL message of the run with EXACTLY ONE of:
ZAGENTS-COMPLETE: <1-3 sentence summary of the verified result>
ZAGENTS-BLOCKED: <what genuinely blocks you>
ZAGENTS-APPROVAL: <action> | <consequences>
Use ZAGENTS-APPROVAL only for the consequential next steps below; emit
it, then STOP and take NO further action until the user decides:
''';

/// Fixed bottom of [openCodeTaskProtocolHeader] — the artifact-line and
/// multi-turn rules, after the category bullets.
const String _protocolTail = '''

If the run created or modified files, ALSO end with this line:
ZAGENTS-ARTIFACTS: <comma-separated paths>

Multi-turn runs: markers ONLY in the FINAL message of the run;
intermediate messages are progress notes.
''';

/// The instruction block the task runner PREPENDS to every objective
/// (v1.57.0): plain deterministic text — byte-for-byte the same output
/// on every call — telling the executing agent to work autonomously,
/// verify before claiming success, and end the run with exactly one of
/// the protocol markers. The approval bullets are built FROM
/// [kOpenCodeApprovalCategories] so the category list exists in exactly
/// one place. The block ends with a newline, ready for the objective
/// to follow on the next line.
String openCodeTaskProtocolHeader() {
  final StringBuffer out = StringBuffer();
  out.write(_protocolHead);
  for (final String category in kOpenCodeApprovalCategories) {
    out.write('  - $category\n');
  }
  out.write(_protocolTail);
  return out.toString();
}
