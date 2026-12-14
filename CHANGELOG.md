# Changelog

Release notes for ZAgents, newest first. This file starts at v1.57.0;
notes for older releases live in the versioned bullets of README.md's
feature list.

## v1.63.0 — the live browser the AI can drive on command: agent-browser on your screen

The Live Browser existed since v1.54.0, but opening it was a manual ritual: the
user had to find the composer icon, open the screen, and flip the mode switch
before the agent could touch the visible page. This release hands the whole
flow to the model — say "buka browser-nya dan tunjukkan" (typed or spoken, the
v1.62 voice queue feeds it like any prompt) and the agent opens the visible
screen itself, takes the wheel, browses while you watch, and hands the wheel
back when done. It is the agent-browser experience, in-app and on-screen.

- **`browser_live_open`** (`tool_defs.dart`, `live_browser_controller.dart`):
  a new agent tool that opens the Live Browser screen ON the user's device —
  attached to the calling chat, optionally loading a first `url` (it beats the
  hibernated restore exactly once; the detach state-reset drops it, so a
  later manual reopen restores the last page instead of replaying a stale AI
  request) — and hands the wheel to the AI (`take_control`, default true). The
  tool's future resolves only once the screen has actually attached, so the
  model's next `browser_navigate` with `context: "live"` acts on the page the
  user is watching instead of racing a hibernated headless slot. The
  UI plumbing stays testable and layer-clean: the controller emits a
  `LiveBrowserOpenRequest` through `liveBrowserOpenRequestProvider`, the
  HomeShell `ref.listen` turns it into the route push, consumes it and shows a
  localized "the AI opened the Live Browser" SnackBar (en/id/es). Failure
  honesty everywhere: a shell that never reacts (lock gate, UI gone) times out
  with "continue with the headless default context instead"; a failed attach
  resolves the waiter instead of hanging; a newer request supersedes the older
  waiter; an attach of a DIFFERENT session (the user manually opened another
  chat's browser mid-request) never resolves the waiter; and a failed open
  restores the pre-request mode so a timed-out open does not silently strand
  the next manual open in AI mode.
- **`browser_live_status`** — the model can now ask before it acts: open?,
  driver (agent / user / closed), owning session, the live context's last URL
  (registry row via the contextual engine) and a hint of what a live operation
  would do right now (refused while the user drives → point at
  `browser_live_control`; headless while the screen is closed → point at
  `browser_live_open`).
- **`browser_live_control`** — take or release the wheel over the visible
  page. `take` re-arms the control gate for agent ops (the same flip as the
  screen's mode switch, usable mid-browse when the user says "lanjutkan
  kamu"); `release` hands driving back to the user, so the agent can finish a
  visible session politely instead of holding the page hostage. Unknown
  actions are rejected before the bridge is touched; a closed screen or a
  different chat's screen answers with the honest pointer to
  `browser_live_open`.
- **Layer seam** (`live_browser_bridge.dart`, new): the executor-facing
  `LiveBrowserBridge` is three function fields (open/status/control) in a
  pure-Dart file — no Flutter, no Riverpod, no di import — so
  `ToolExecutor` keeps its platform-free shape; di.dart adapts the controller
  onto it, a null bridge degrades to "the live browser UI is unavailable in
  this build", and the three tools sit behind the same Settings → automation
  guard as every other browser tool.
- **System prompt** (tool_defs.dart): a new live-browser guideline teaches
  the model WHEN to open the screen (the user wants to watch), to pass
  `context: "live"` to every browser tool afterwards, to stop retrying live
  ops while the user drives and take the wheel instead, and that a closed
  screen means context "live" runs headless. The README tool table gains the
  three tools (and drops its fossil "12 tools" count).

## v1.62.0 — the voice call that keeps listening: prompt-queue multitasking and a never-deaf mic

The call line stopped listening after the first utterance on many devices, and
everything spoken while the agent worked could be silently lost. This release
rebuilds the call around two guarantees: the mic never goes deaf on its own,
and every settled utterance is one queued prompt — multitasking by design.

- **Never-deaf re-arm loop** (`voice_stt_service.dart`): a refused re-listen
  now enters an exponential backoff ladder (300ms, 600ms, 1.2s, 2.4s, 4.8s —
  ~9s of patience instead of the flat 1.5s that burned all five retries while
  the recognizer was still tearing down, the "only listens once" bug); the
  ladder resets on every healthy event (a successful re-listen, a `listening`
  status, a settled final). A `notListening` that outlives its `done` (OEM
  recognizers that never send one) gets its own slower re-arm — the old loop
  waited forever and went silently deaf. A permission error disarms the loop
  immediately and surfaces honestly instead of churning. The one-mic race
  shield is re-checked inside the re-listen itself.
- **The prompt queue** (`voice_call_controller.dart`): settled utterances FIFO
  into a bounded queue (8) and run strictly in speaking order, each exactly
  like the same words typed into the composer — speaking while the agent
  thinks, works a long tool run or answers aloud now queues instructions
  instead of overwriting them (the old newest-wins slot discarded everything
  but the last utterance). Cumulative final re-delivery (a, a b, a b c) is
  collapsed while the earlier final is still queued. A busy chat past the
  patience cap re-queues the utterance at the head — never dropped, never
  refined twice — and the wait caps now COMPLETE their waiters so a wedged
  chat run can no longer park the turn loop forever.
- **Barge-in that cannot wedge**: a cut completer releases the awaiting speak
  the instant it is cut (barge-in, hang-up, restart) — an engine whose
  speak() future never settles can no longer freeze the turn loop; a fresh
  call starts from a hard-reset loop (queue, in-flight flag, hanging speak).
- **One recognizer, one owner** (`composer_actions.dart`): the composer
  dictation mic is refused with a localized hint while a voice call is live
  (the call is the microphone surface), and starting a call stops any
  running dictation so the composer's listening state stays honest.
- Tests: STT re-arm regressions (permission disarm, `notListening` re-arm,
  ladder reset), panel flows for the three-utterance queue, cumulative-final
  collapse, the hanging-TTS barge-in, and the composer-mic guard.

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
