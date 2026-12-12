# Changelog

Release notes for ZAgents, newest first. This file starts at v1.57.0;
notes for older releases live in the versioned bullets of README.md's
feature list.

## v1.58.0 — the multilingual real-time voice call system

Two-way voice calls in ~40 languages on the device's own STT/TTS engines,
built provider-independent: a registry (`voice_languages.dart`) carries the
language/locale tables; a transcript-driven detector + consensus
(`voice_language_detector.dart`) identifies the spoken language and only
switches after stable evidence (single foreign words never flip the call);
a command parser (`voice_language_commands.dart`) honors explicit requests
(speak English / gunakan bahasa Indonesia / 日本語で話してください /
parle français) and translation modes; the reply language follows the
user's turn language automatically or stays pinned per settings.

- Voice call screen + controller (`voice_call_screen.dart`,
  `voice_call_controller.dart`): mic -> live caption -> language detect ->
  LLM/execution turn -> spoken reply in the matched language; barge-in
  cuts TTS mid-utterance; language switches steer the mic locale without
  restarting the call; conversation memory rides the normal chat config.
- Multilingual OpenCode execution: with execution mode on, spoken
  objectives run on the connected VM via `voice_opencode_bridge.dart` —
  VM-facing instructions stay English, the user-facing reply is spoken in
  the user's language, artifact paths preserved verbatim; consequential
  actions pause the call and are resumed by a spoken approve/deny.
- TTS (`voice_tts_service.dart`, flutter_tts) and STT
  (`voice_stt_service.dart`, speech_to_text) wrappers intersect the
  engine's reported languages with the registry — only verified pairs are
  treated as supported; dead engines degrade to muted/typed modes, never
  crash.
- Voice settings screen: auto-detect toggle, response language picker
  (~40 languages + Automatic), TTS voice/rate, translation mode, test
  voice button; call entry from the app bar phone button.
- Honest limitations, documented: language detection rides the FINAL
  transcript (the STT plugin exposes no live language id); voice quality
  depends on the device's installed STT/TTS engines; real-world
  end-to-end voice testing (the spec's 18-scenario list) is manual — the
  automated suite covers the state machine, channel plumbing and parsing.

## v1.57.0 — OpenCode Serve as a real execution engine

The connected `opencode serve` instance stops being just a chat transport
and becomes the engine that actually executes work — on its own machine,
inside its own tool loop — with honest guards around every step.

- **"OpenCode execution mode" toggle** (Settings, visible only while the
  active engine is OpenCode Serve): every chat message becomes the
  objective of a multi-step run on the connected server — the server's
  agent plans and calls its own tools while live progress streams into
  the chat, and artifacts and approval questions render in chat. Toggle
  off keeps the v1.56 persistent-session chat exactly
  (`lib/ui/screens/settings_screen.dart`,
  `lib/services/agent_controller.dart` — `_completeViaOpenCodeExecution`).
- **OpenCode Tasks screen** (Settings → OpenCode Tasks): create, run,
  stop, resume, approve/deny and delete delegated tasks; per-task journal
  (tool activities, retries, errors); artifact download via
  `GET /api/fs/read` into `<documents>/opencode-artifacts/<taskId>/`; and
  a connection card probing `GET /api/info` + `GET /api/session/active`
  (`lib/ui/screens/opencode_tasks_screen.dart`).
- **OpenCodeTaskRunner** (`lib/services/opencode_task_runner.dart`):
  bounded step budget, session-404 self-heal, retryable-error backoff,
  interrupt-on-stop, approval pause/resume, and per-turn checkpointing
  into the task repository. Anti-duplication resume rule: tasks still
  running after an app restart become `interrupted` and are NEVER
  auto-restarted (`lib/services/opencode_task_model.dart`,
  `opencode_task_repository.dart`).
- **OpenCodeVmClient** (`lib/services/opencode_vm.dart`) — real
  endpoints, verified against the OpenCode v2 OpenAPI: `GET /api/fs/read`,
  `POST /api/experimental/fs/write`, `POST /api/shell` +
  `GET /api/shell/{id}/output`, `GET /api/session/{id}/diff`,
  `GET /api/info`, `GET /api/session/active`. Tolerant parsing degrades
  unknown shapes to a null or empty result instead of fabricating
  success; only transport errors and non-success HTTP statuses raise
  `OpenCodeVmException`.
- **New SSE parsing**: `session.tool.input.started`,
  `session.tool.success` and `session.tool.failed` events are parsed per
  turn and streamed into the task journals as tool-activity lines
  (`lib/services/opencode_client.dart` — `runTurn`).
- **Approval gate**: the ZAGENTS-APPROVAL marker protocol
  (`lib/services/opencode_approval.dart`). Honest note: enforcement is
  cooperative — the executing agent is instructed to stop, and the app
  never auto-answers on the user's behalf; the gate is not a sandbox.
  The covered categories: sending email or external messages, publishing
  content, financial transactions, purchases, deletion of important
  files/data, canceling paid subscriptions, modifying or canceling
  meetings, security/access-control changes, and destructive or
  irreversible operations.
- **Tests**: `test/unit/opencode_approval_test.dart`,
  `test/unit/opencode_task_runner_test.dart`,
  `test/unit/opencode_task_repository_test.dart`,
  `test/unit/opencode_vm_test.dart`,
  `test/unit/opencode_client_turns_test.dart`, and
  `test/widgets/opencode_execution_chat_test.dart`.
