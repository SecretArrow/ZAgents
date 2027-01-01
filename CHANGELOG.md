# Changelog

Release notes for ZAgents, newest first. This file starts at v1.57.0;
notes for older releases live in the versioned bullets of README.md's
feature list.

## v1.71.0 — the Ubuntu file bridge, the Settings hub, and the perfected voice call

Four user asks, one release.

**Files that finally meet the AI's files.** The OpenCode Native agent
writes into its own embedded Ubuntu machine (`/root/zagents/…`), so a
file "created in chat" never showed in the Files tab — two disjoint
trees, zero code connecting them (the exact "AI says it copied, Files
says empty" screenshot). This release builds the bridge:

* A read-only UBUNTU FILE MANAGER over the whole guest filesystem
  (browsable even while the machine is stopped — the proot root is
  plain app storage): quick-jump chips for the AI output folder, the
  guest home and the full machine; text preview, share, and
  **Copy to this chat**, which pulls any guest file into the active
  chat's Files workspace under `ubuntu/<path>` where rename/zip/export
  all work.
* The Files tab pins an "Ubuntu files" row at the workspace root —
  visible even when the folder is empty — and the OpenCode Native
  settings card gains a browse-files button.
* The guest's TMPDIR is pinned to /tmp: the Android app env leaked into
  the proot guest and made tools materialize the whole
  `/data/user/0/…/cache/…` tree inside the rootfs.

**Language lives in Settings only.** The app-bar quick language menu is
gone (the one place to switch is Settings → Appearance & Language —
and a regression test now guards its absence).

**Settings is a hub now.** The 19-section single page is ten category
screens, each its own activity: Connection & Providers, AI Behavior,
Voice (the voice settings tile is no longer accidentally hidden behind
the OpenCode engine gate), OpenCode Native, Automation & Background,
Appearance & Language, Privacy & Security, Data, Extensions, About &
Updates. Every existing key and behavior is verbatim; the tests were
retaught the new navigation (62 targeted settings tests, plus a
no-overflow sweep of all ten sub-screens at 360dp).

**The voice call, perfected.** From a full audit, the eight defects
that made it "kurang sempurna":

* The re-arm loop now re-claims the STT channel — a dictation that
  initialized mid-call used to leave every following session deaf
  (the "listens only once" class, closed for good).
* The echo guard's tail window scales with the configured silence
  threshold — at settings ≥ 2.5 s the assistant's own late echo final
  slipped past the fixed 2 s window and it answered ITSELF (the
  self-talk spiral).
* A stalled/failed AI refinement used to DROP the spoken turn — it is
  capped at 12 s and falls back to the raw transcript: your words
  always go through.
* A hung TTS speak wedged the call in `speaking` forever — a 90 s cap
  releases the loop, and TTS failures now surface an error instead of
  a silent mute.
* The silence watchdog schedules its own fallback re-arm when a wedged
  recognizer never emits the terminal status (deaf-line dead-end).
* Cumulative final re-deliveries of the IN-FLIGHT turn no longer
  double-send the same words.
* Panel polish: live duration timer, N-queued badge, real spinner
  while connecting, a call-end icon on the hang-up button, echo
  partials kept off the live caption, and flexible layout at 320dp.
* TTS voice resolution is cached per call (one platform round trip
  per reply removed); the settings voice picker stays uncached.

Gates: analyze clean; 1923 automated tests green (+3 live tests, re-run
against the real 258 MB bundle and a real `opencode serve` boot on this
host: 3/3 green); pubspec 1.71.0+119.

## v1.70.2 — the install-failure fix: a built-in extractor, an install log, and a copy-error button

A real device hit "extract failed: this device cannot unpack the
bundled rootfs" — both extraction tiers had failed and the in-memory
refusal was all the user saw, with NO indication of what actually went
wrong. This release makes the install work where it used to fail, and
makes every future failure self-explanatory.

* NEW tier 2: a BUILT-IN streaming extractor — pure-Dart gunzip + tar
  parsing (files, directories, symlinks with verbatim targets,
  hardlinks via /system/bin/ln with a copy fallback, GNU long names,
  PAX path/linkpath), O(1) memory, NO external tools and NO extra disk
  copy. It replaces the old gzip+plain-tar tier whose 700 MB second
  copy ENOSPC-failed on tight devices and whose toybox-gzip dependence
  broke on ROMs without it — the exact combined failure that produced
  the error above. Live-verified against the real 258 MB bundle:
  entry-for-entry parity with the reference unpack (36,957 files +
  1,306 symlinks), and unit-verified against GNU and PAX format
  tarballs.
* Disk-full writes now FAIL LOUDLY: a swallowed close() error used to
  turn a half-written tree into a silent "extracted OK" (found live);
  the log now names the exact file and errno.
* The INSTALL LOG: every tier attempt, failure and fallback streams
  into the Settings log tile while installing (not just while
  booting), and the auto-install error surfaced in chat carries the
  last log lines.
* The COPY-ERROR button: on any error the OpenCode Native card gains a
  copy icon that puts a full error report (version + message + log) on
  the clipboard — paste it instead of re-downloading blind.
* The final refusal message no longer blames the APK ("reinstall") —
  it points at the log, which now actually says what happened.

## v1.70.1 — live-tested: the cold-boot catalog wait + the free-quota escape hatch

This release comes from a REAL live run of the embedded machine on a
host sandbox: the actual 258 MB bundle was unpacked by the production
Dart code, the actual `opencode serve` was booted from it, and the
app's own transport completed a chat turn against the real inference
service — no mocks between the app and the server. Two live findings
got fixed:

* A cold first boot answers `/api/model` with an EMPTY list for
  ~20-25 seconds (opencode fetches its models.dev snapshot in the
  background; measured live). The auto-model resolver now polls the
  catalog for up to a minute instead of dead-ending the first message
  with no model.
* opencode's public models ride a FREE TIER with a usage quota; an
  exhausted quota surfaces as "Free usage limit reached" (observed
  live). The chat error now appends the escape hatches: try again
  later, or add your own provider API key to the opencode config inside
  the embedded machine for paid models.
* A reusable LIVE harness ships with the repo
  (`test/live/opencode_native_live_test.dart` + `scripts/ocn_live_prep.sh`):
  it boots the real serve under qemu-aarch64 from the published APK and
  drives install → progress → boot → catalog → chat through the
  production Dart code. Skipped unless OCN_LIVE=1, so CI is untouched.
  Live results: 2/2 green (real extraction with monotonic du-sampled
  progress; real serve, password-auth probe, 401 without the key,
  catalog, auto-resolved model, real wire round-trip).

## v1.70.0 — OpenCode Native zero-setup: no API key, no model pick, real progress

The v1.69.x audits proved the machine ships intact and the runtime is
robust — but the app could still ASK THE USER FOR THINGS the embedded
engine owns: selecting OpenCode Native on a fresh install and sending
the first message was rejected with "missing API key" (the preset's key
IS the runtime-generated serve password, which only exists after the
install that very message was supposed to trigger), the model picker
refused to load its catalog without a key, and a fresh preset had no
model at all ("model not set"). All three dead ends are gone.

* Send/edit/regenerate/cron validation skips the key AND model checks
  for the native engine — the transport resolves both itself.
* The transport now auto-resolves the model: an empty model on a native
  request fetches the live password-authenticated catalog, uses its
  first entry, and persists it to the preset + active connection, so
  the picker and every later send are pre-filled.
* The model picker treats the native engine as always-authenticated and
  injects the runtime password into the catalog fetch; the Tasks screen
  substitutes the runtime password for a native preset whose key is not
  synced yet.
* A REAL extraction progress bar: while the ~700 MB rootfs unpacks the
  runtime samples the extracted tree (du -sk, throttled, monotonic
  2-98%) and emits percentage progress — shown in the Settings card AND
  in a new chat banner above the composer (determinate bar + % while
  unpacking, indeterminate spinner + status detail while proot/serve
  boots). Sampling is best-effort: a failing/absent du never breaks the
  install, tiny bundles skip the sampler entirely.
* The extraction tiers moved behind a single try/finally so the
  sampler timer dies on every exit path (success, fallback, failure) —
  no leaked timers, no UI lag.
* Tests: 4 widget tests for the banner (idle/determinate/indeterminate/
  non-native) + resolver tests (empty model resolves, preset model
  never does) + progress-math tests. Suite: 1912/1912 green, analyze
  clean.

## v1.69.7 — the release-gate fix: merged-usr /bin is a symlink, not a directory

The v1.69.6 run rebuilt the 258 MB bundle cleanly and died on the NEW
order-independent inject gate: it required `./bin/` as an exact listing
line, but on merged-usr Ubuntu 26.04 `/bin` is a SYMLINK to `usr/bin`
and tar lists symlinks WITHOUT a trailing slash (`./bin`). Same
self-inflicted-gate failure class as v1.69.5 — the bundle was healthy.

* The gate now matches each required top-level name in either form
  (`./bin` or `./bin/`), still order-independent.
* No app code changed beyond the version constant (`kAppVersion`
  1.69.7, pubspec 1.69.7+115). The v1.69.6 runtime/feature fixes (see
  below) ride in this release unchanged.

## v1.69.6 — the autofix pass: the post-install runtime, every feature audited

v1.69.5 proved the bundled Ubuntu machine ships intact inside the APK;
this release fixes what happens AFTER install. A five-agent audit of
the whole app surfaced 39 defects; all crash-class and functional ones
are fixed here, verified by the full 1904-test suite.

OpenCode Native runtime:

* `ensureReady()` now awaits the in-flight operation instead of tailing
  the state stream — the old wait hung FOREVER when an install or stop
  ended in `stopped` (no further event ever arrives), and two
  concurrent first messages produced raw 'busy' errors instead of one
  shared install.
* `install()`/`start()` catch unexpected throws and land in `error`: a
  ProcessException (exec format, missing loader) used to leave the
  phase stuck in `starting` with only Uninstall offered by Settings.
* Tier-2 gunzip fixed — `zlib.decoder` is the RFC1950 codec and can
  never read the bundle's RFC1952 gzip header, so tier 2 ALWAYS failed
  and real installs fell through to the OOM-prone in-memory tier.
* Every extraction tier starts from an EMPTY rootfs and a failed
  install wipes its partial tree — no Frankenstein rootfs after a bad
  tier, and the tier-2 plain tar is deleted on every exit path.
* Bundle sanity gate before unpack (>= 30 MB + gzip magic): a truncated
  cache payload now fails with a clear message instead of cascading
  into tier 3.
* New `getDiskInfo` channel + free-space gate (1.5 GB bundled / 1 GB
  download floor) and `getRuntimeInfo.isArm64` + ABI gate — a
  an armeabi-v7a/x86_64 install now refuses BEFORE downloading 33 MB it
  cannot execute.
* Tier 3 refuses images > 64 MB with a clean error instead of
  OOM-killing the app on the real 700 MB image.
* Stale process monitors cannot poison a fresh boot (identity checks);
  a failed start no longer flickers `stopped` before `error`; a fresh
  boot starts with a clean log tail; orphaned `opencode serve`/proot
  processes (a SIGKILLed proot auto-detaches its tracees) are swept by
  name before every boot and after every stop.
* `/system/bin/tar` and `/system/bin/chmod` preferred over PATH lookup;
  the rootfs download gains connect and stream timeouts; the download
  tarball is deleted on failure too.
* The model picker auto-boots the native server before fetching its
  catalog (no more catalog error after a reboot); the Settings card
  disables actions on the new `runtime.isBusy`.

Voice call: hang-up during 'connecting' can no longer re-open the mic
or resurrect the panel (start/end epoch guards); a failed turn no
longer resurrects an ended call; the STT service re-claims the plugin's
static status/error callbacks at every listen (the 'call listens only
once' root cause); a Dart-side silence watchdog enforces the threshold
even when the platform ignores `pauseFor`.

Cron + background: a running job reserves its next slot BEFORE dispatch
— long agent runs no longer re-fire every 15 s (duplicate chats,
notifications, API spend); `tick()` is single-flight; `cron_create`
validates `prompt` for chat/agent actions; standby upgrades the live
foreground service to specialUse even mid-run (Android 15 6 h dataSync
cap); the wake-lock re-arm genuinely re-arms (release + re-acquire);
both foreground services override `onTimeout` so an expired dataSync
quota stops gracefully instead of crashing the whole app on Android 15+.

Live browser + providers + modules: double back/close can no longer pop
the HomeShell root route (the blank-app bug); deleting the active
provider carries `engine` to the fallback preset; stopping llama-server
during 'starting' no longer reports 'failed' after 90 s;
`ModuleRuntime.run` no longer leaks its context token on early returns.

Android: ACCESS_NETWORK_STATE declared explicitly (the guest DNS feed
relied on a plugin's merged manifest); `getRuntimeInfo` gains
`isArm64`; new `getDiskInfo` returns StatFs free/total bytes.

CI: the rootfs inject gate is order-independent (top-level membership
check instead of the positional second line — the v1.69.5 failure
class); curl retries on the proot fetch; `apt-get update` before the
apksigner install. The rootfs cache key is untouched, so this release
reuses the 258 MB bundle instead of cold-rebuilding it.

## v1.69.5 — the release-gate fix: the bundle listing must not SIGPIPE tar

The v1.69.4 run PROVISIONED the bundled rootfs end to end under qemu —
python3 + nodejs + npm + git + the opencode CLI, a 258 MB bundle — and
died on the inject step's own sanity check: `tar -tzf … | head -n 2 |
tail -n 1` closes the pipe early, tar died with SIGPIPE, and `set -euo
pipefail` promoted that into a gate failure on a perfectly healthy
258 MB bundle.

* release.yml now lists the bundle to a temp file and reads its second
  line with sed — no early close, no SIGPIPE, same corruption check.
* The provisioning cache holds the 258 MB image (recipe unchanged), so
  this release's run reuses it instead of re-provisioning.
* No app code changed beyond the version constant (`kAppVersion`
  1.69.5, pubspec 1.69.5+113).

## v1.69.4 — the provisioning fix: gpgv is its OWN package in resolute

The v1.69.3 bootstrap worked (ports-only sources fetched, apt lists
read) but the two-phase design missed a packaging fact: resolute's
`gnupg` does NOT depend on the `gpgv` binary apt's verification method
execs — so the verified-mode update STILL said "Could not execute
'gpgv'", the run fell back to the trusted lists, and the big tool
install then refused with "There were unauthenticated packages and -y
was used without --allow-unauthenticated".

* `build_rootfs.sh` installs `gpgv` explicitly in the bootstrap phase
  (small, main), then attempts the tool install in verified mode with
  an explicit `--allow-unauthenticated` fallback for unauthenticated
  lists. The opencode CLI gate now also accepts the npm fallback's
  `/usr/bin/opencode` location.
* No app code changed beyond the version constant (`kAppVersion`
  1.69.4, pubspec 1.69.4+112).

## v1.69.3 — the provisioning fix: a two-phase apt bootstrap for a gpgv-less Base

The v1.69.2 run finally EXECUTED the arm64 guest (binfmt F-flag +
chroot confirmed working) and hit the next layer: Ubuntu Base 26.04
ships no `gpgv` binary, so `apt-get update` refused every repository
("Could not execute 'gpgv' to verify signature"), and the Base's own
stock deb822 sources pointed at archive.ubuntu.com — which does not
serve the arm64 archive at all.

* `build_rootfs.sh` now deletes the stock sources and writes deb822
  ports-only sources (signed-by the keyring the Base DOES ship), then
  bootstraps in two phases: `Trusted: yes` → install gnupg (the gpgv
  binary) → flip to verified mode for the real tool install. A failed
  verified update downgrades to the bootstrap lists with a warning
  instead of killing the build.
* No app code changed beyond the version constant (`kAppVersion`
  1.69.3, pubspec 1.69.3+111).

## v1.69.2 — the release-gate fix: binfmt's F-flag needs no host qemu file

The v1.69.1 run got one step further (setup-qemu-action GREEN) and
still died at provisioning — on the script's own assertion:

```
::error::/usr/bin/qemu-aarch64-static missing
```

Wrong assertion. docker/setup-qemu-action registers binfmt with the
F-flag: the kernel OPENS the interpreter at registration time and
holds the descriptor, so foreign-arch execs resolve EVERYWHERE —
chroot included — and the interpreter file never has to exist on the
host (the tonistiigi/binfmt flow deliberately leaves it that way).

* `build_rootfs.sh` now asserts ONLY the binfmt handler
  (`/proc/sys/fs/binfmt_misc/qemu-aarch64`), drops the host-file
  check, and no longer copies the qemu binary into the chroot (nothing
  to copy, nothing to clean up before packing).
* No app code changed beyond the version constant (`kAppVersion`
  1.69.2, pubspec 1.69.2+110).

## v1.69.1 — the release-gate fix: arm64 binfmt comes from setup-qemu-action, not apt

The v1.69.0 tag's Release run died at the new rootfs provisioning step
with `E: Package 'qemu-user-static' has no installation candidate` —
current runner images no longer expose that package to a plain
`apt-get install`. The recipe now takes the canonical route:

* `release.yml` registers the arm64 binfmt handler with
  `docker/setup-qemu-action@v3` (platform `arm64`) on cache misses —
  the action both registers binfmt with the F-flag and drops
  `/usr/bin/qemu-aarch64-static` onto the host, which the script
  asserts before chrooting; `build_rootfs.sh` no longer installs
  anything via apt and fails loudly with an actionable message when
  binfmt is missing.
* No app code changed beyond the version constant (`kAppVersion`
  1.69.1, pubspec 1.69.1+109).

## v1.69.0 — OpenCode Native fully bundled: the whole Ubuntu machine rides in the APK

The v1.68.0 embedded machine still fetched its world at setup time — the
Ubuntu Base rootfs downloaded on install (33 MB) and apt + the opencode
installer reaching the network on first boot. That's gone. The APK now
carries the ENTIRE pre-provisioned environment, so OpenCode Native works
from tap to serve with zero internet:

* **A pre-provisioned rootfs built at BUILD time** (`scripts/build_rootfs.sh`):
  the pinned Ubuntu Base 26.04.1 arm64 image is unpacked on the release
  runner, provisioned UNDER QEMU (binfmt + `qemu-aarch64-static` chroot)
  — `apt-get install python3 python3-pip nodejs npm curl ca-certificates
  git`, the official opencode CLI installer with the npm fallback, the
  `/root/.zagents/provisioned` stamp written, apt caches and lists
  cleaned — then repacked and shipped as `jniLibs/arm64-v8a/
  libzagents-rootfs.so` (the same native-lib trick as proot and
  libllamaserver; `useLegacyPackaging` extracts it to nativeLibraryDir,
  `keepDebugSymbols` keeps AGP's strip off the non-ELF payload). The
  image is cached by the recipe hash — the ~20-minute provisioning only
  reruns when the recipe changes. Hard gates in release.yml: gzip
  magic, a rootfs-shaped tar listing, ≥30 MB size, and the in-APK
  presence check; the script itself refuses to emit a bundle missing
  python3/node/npm/the CLI/the stamp.
* **The install is a pure offline unpack.** The runtime prefers the
  bundled image and never touches the network: OS `tar -xzf` first
  (streaming, RAM-flat, preserves symlinks and modes — Android's toybox
  tar handles gzip), then a streaming dart:io zlib pass + plain
  `tar -xf`, then the in-memory pure-Dart decoder as the last resort.
  Because the bundle already contains the provisioning stamp, the boot
  script skips apt entirely and `opencode serve` answers in seconds on
  first run. The download flow stays as the fallback for APKs built
  without the bundle (forks, dev builds).
* **First-touch auto-install.** `ensureReady` no longer errors on a
  not-installed runtime when the bundle is present: the first chat
  message unpacks the machine and boots it — picking "OpenCode Native"
  and sending one message is the whole setup. Without the bundle the
  honest Settings-first error stands.
* **The usrmerge symlink bug** (latent in v1.68.x, never hit before a
  device install ran): the in-memory extractor turned every symlink
  entry (`/bin` → `usr/bin`, `/lib64` → `usr/lib64`…) into an EMPTY
  DIRECTORY — a guest with no `/bin/sh`. Symlinks are now created as
  links (and `isSymbolicLink` is checked before `isFile` — in archive
  4.x a symlink entry's `isFile` stays true), the OS-tar paths were
  always correct, and tests pin both.
* Settings' OpenCode Native subtitle now says the machine is bundled
  and installs offline — localized in English, Bahasa Indonesia and
  Spanish. 5 new tests pin the bundle contract (offline install with
  the downloader never called, symlink survival, first-message
  auto-install + boot, the download-path symlink fix, the asset name).

## v1.68.2 — the proot release-gate fix: loader-m32 is 32-bit ARM by design

The v1.68.1 tag sailed through the quality gate (the v1.68.0 flake fix
held) but died at the NEXT gate: the release workflow's proot
verification demanded all three injected binaries be aarch64 ELFs —
and `libproot-loader-m32.so` failed it with:

```
ELF 32-bit LSB executable, ARM, EABI5 version 1 (SYSV), statically linked
```

That is not a broken artifact; it is the file working as designed.
`loader-m32` is proot's 32-bit ARM companion loader, exec'd only when
proot needs to trace a 32-bit-personality child — the exact pair
Termux and proot-distro have always shipped. The pinned upstream
release (same tag, same SHA-256, verified `OK` by the workflow itself)
is correct; the check was wrong.

* `release.yml` now verifies each proot file against its OWN expected
  machine: `libproot.so` and `libproot-loader.so` must be
  `ARM aarch64`, while `libproot-loader-m32.so` must be the 32-bit ARM
  ELF (`ELF 32-bit LSB executable, ARM`). The packaging guards were
  already right (`**/libproot*.so` keepDebugSymbols +
  `useLegacyPackaging`), so nothing else changes — the built APK is
  byte-identical to what v1.68.1 would have shipped.
* No app code changed beyond the version constant (`kAppVersion`
  1.68.2, pubspec 1.68.2+107).

## v1.68.1 — the release-gate fix for v1.68.0

The v1.68.0 tag's Release workflow died in the quality gate on a
timing flake, so the OpenCode Native build never published. This patch
re-tags the green tree:

* `module_runtime_concurrent_test.dart`: the "overlapping runs route
  chat.emit to the right chat by token" test picked each run's
  correlation token by LIST INDEX — but the two `runtime.run()` setups
  are async and may register their invocations in either order, so on a
  slow runner the tokens were swapped and the emit landed on the wrong
  chat's assertion (the exact "Expected hello-from-B, Actual
  hello-from-A" failure that killed the release). The test now gives
  each module a distinct entry source and resolves each token by the
  module it executes — order-independent and deterministic. No
  production code changed.

## v1.68.0 — OpenCode Native: the embedded Ubuntu machine inside the app

The new "OpenCode Native" provider makes the AI run inside a REAL Linux
that physically lives in the app — no Termux, no PC, no paired server, no
root:

* **An entire Ubuntu 26.04 LTS (arm64) userland embedded in the app.**
  proot (ptrace-based, the technique Termux proved on stock Android)
  plus its loaders ship inside the APK as `libproot.so` /
  `libproot-loader.so` / `libproot-loader-m32.so` — `release.yml`
  downloads the pinned, SHA-256-verified Android-NDK build into
  `jniLibs/arm64-v8a` at build time, riding the same
  `useLegacyPackaging` + `keepDebugSymbols` guards `libllamaserver.so`
  established (Android 10+ forbids exec() of app-data files, so the
  binaries MUST live in the APK's lib dir).
* **One-tap install from Settings.** The official Ubuntu Base 26.04.1
  arm64 rootfs (33 MB, pinned by its published SHA-256) is downloaded
  from cdimage.ubuntu.com and extracted under the app's documents
  folder; the runtime then generates the serve password and writes it
  into the "OpenCode Native" provider preset automatically.
* **First boot provisions python3 + nodejs + npm + the opencode CLI**
  inside the rootfs (official `https://opencode.ai/install` script,
  npm fallback), then execs `opencode serve` on 127.0.0.1:4097 — a
  port distinct from the paired-server 4096 so both flavors can run
  side by side. Later boots skip provisioning and are instant. The
  provisioning log streams into the Settings card so a slow first start
  is never a black box.
* **Everything the OpenCode Serve stack already does now works against
  the embedded machine**: the same session-protocol transport (chat,
  execution mode, control modes, persistent per-chat sessions), the
  same live model picker (`GET /api/model`), the same VM tools
  (shell, file read/write, diffs), the same OpenCode Tasks screen —
  the tasks screen now resolves the ACTIVE OpenCode endpoint (native
  when the active provider is native) and auto-boots the machine before
  the first run.
* **Auto-start.** Picking "OpenCode Native" in the provider picker
  tops the list with the embedded machine; the first chat message to
  an installed-but-stopped runtime boots proot + serve before the
  request lands, so using the provider never requires a manual Start.
* New `zagents/native` MethodChannel feeds the runtime the two facts
  Dart cannot derive: `nativeLibraryDir` (where the APK extracted
  proot) and the active network's DNS servers (written into the
  guest's `/etc/resolv.conf`; public fallbacks keep apt working).
* Settings gets an "OpenCode Native" section (at the list's end, so no
  existing tile shifts): phase-driven status, download progress, the
  boot-log expansion while the first start provisions, Install /
  Start / Stop and Uninstall behind a confirmation — localized in
  English, Bahasa Indonesia and Spanish.
* 17 new tests pin the contract: the pinned rootfs URL + SHA-256, the
  install state machine, the proot argv/env/boot-script launch, the
  never-ready failure mode, the busy guard, `ensureReady` auto-start
  semantics, preset seeding order, engine parsing and the catalog
  routing; the settings widget suite covers the new section.

## v1.67.1 — the release-gate fixes for v1.67.0

The v1.67.0 tag landed on the first push of the branch, before three
gate issues were fixed on top of it — this patch version re-tags the
green tree so the signed release builds the working commit:

* `di.dart`: an explicit `Provider<CronSchedulerService>` annotation
  breaks the new top-level inference cycle (the scheduler and the
  tool executor close over each other through the cron bridge).
* `home_shell.dart`: the standby listener takes `bool?` previous.
* The Kotlin service keeps the nullable-safe extras read in the
  standby else-branch (the only `when` branch without a non-null
  smart cast), so the Android build compiles again.
* Test wording pinned to the new live-default schema/prompt text.

## v1.67.0 — the real assistant: visible browsing, background standby, self-scheduled tasks

Three gaps kept ZAgents from behaving like an actual assistant, and all
three close together:

* **The AI's browsing is now ALWAYS visible.** The agent's browser tool
  calls without an explicit `context` used to land in an anonymous
  per-chat slot the Live Browser screen never showed — so the user
  opened that screen to a blank page while the AI browsed invisibly
  (the exact "why is it empty every time I open it" report). The
  executor now routes those calls to the chat's **live named context**
  — the persistent, auto-provisioned, hibernating session the Live
  Browser screen attaches to: headless while the screen is closed, and
  the moment the user opens it they land on the page the agent is
  actually driving. Explicit contexts (a second login via
  `browser_context_create`), subagent worker pins, session-less
  callers and single-engine builds keep their old routing; the system
  prompt now teaches the model that the live session IS its default
  browsing surface.
* **Assistant standby** (new `AppSettings.backgroundStandby`, off by
  default): one long-lived foreground-service hold that survives
  BETWEEN agent runs, so Android can no longer freeze the process and
  the cron scheduler keeps firing on time while the app is minimized
  or the screen is off. The service boots in a dedicated STANDBY mode —
  the Android 14+ `specialUse` foreground type with the declared subtype
  ("assistant standby"), because the `dataSync` type agent runs use is
  capped at ~6 h/day on Android 15 and could never carry a 24/7 standby;
  once the service has run standby once it never downgrades while the
  standby still holds. It refcounts with the per-run holds (a run's
  step text owns the notification while it holds; the standby heals
  after), shows an informational notification ("Schedules armed · N
  active · next HH:MM") refreshed every 10 minutes — which also
  re-arms the native wake lock's 2-hour safety valve — and is applied
  idempotently at boot and through ONE listener (HomeShell) so every
  writer (Settings, the Cron screen, a backup restore) converges.
  Toggle: Settings → "Keep ZAgents alive in the background", or the
  same switch on the Cron screen.
* **The AI manages its own cron jobs** — five new tools
  (`cron_list`, `cron_create`, `cron_toggle`, `cron_delete`,
  `cron_run_now`) wired through a UI-free `CronControlBridge` onto the
  same persisted store the Cron screen edits. Ask "every day at 7 give
  me the weather" and the model creates the job itself, verifies it
  with `cron_list` and tells you the next fire time. Session separation
  is in the contract: a chat-action job created from a conversation
  defaults its target to THAT conversation (`chatSessionId: ""` keeps
  the editor's new-chat-per-fire behavior), the telegram action stays
  editor-only so bot tokens never ride in chat transcripts, and the
  headless **agent action now gets a per-job workspace**
  (`sessions/cron-<jobId>/`) — stable across fires, never mixed with
  any chat's files or another job's.

New tests pin all three: the live-default routing (per-chat rows,
explicit-context wins, subagent/session-less/single-engine escapes),
the standby refcount against the real method channel, the
`CronControlLogic` store contract (replace-by-name, session-separation
defaults, honest errors) and the executor half (validation, bridge
forwarding, automation-off refusals).

## v1.66.0 — the silence sentence: a 2-second pause is the end of the utterance

The voice call's ears were the platform's mood: when an utterance "ended"
was whatever the OS recognizer felt like — sometimes after one second,
sometimes never until the session hard-timed-out, which is the "it heard
me but never answered" drift. Now the call ends every utterance on the
user's own terms:

* **The silence threshold** (new `AppSettings.voiceSilenceSeconds`, default
  **2.0 s**) rides every listen session the call starts. After that long
  with no NEW recognized words, the session ends and the words collected
  up to the silence land as ONE settled final — the sentence that is
  processed as a chat prompt, exactly like typing it. The mechanics are
  the plugin's own endpointing (`SpeechListenOptions.pauseFor`): on
  Android it is the recognizer intent's
  `EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS`, and the plugin's
  Dart layer stops the session itself when no new result arrives for that
  long (a stubborn platform's flush is covered by the plugin's
  finalTimeout promotion of the last partial).
* **The line keeps listening.** The flush is just another platform
  session end to the v1.62.0 re-arm loop: the mic re-arms immediately and
  waits for the NEXT utterance — speak, pause two seconds, speak again,
  and each sentence is its own turn in the open chat. Nothing about the
  call's lifecycle changed: only the hang-up button ends it, and
  multitasking (listen while the agent thinks, works, answers) is
  untouched.
* **The threshold is a setting.** Voice settings grows a half-second-grid
  slider (1.0–10.0 s) under "Silence threshold", persisted with the rest
  of the settings and carried into every session a call starts (re-arms
  included, language switches included).

## v1.65.1 — the release-gate lint fix for the control-mode constructor

The v1.65.0 release gate failed on exactly one analyzer info: the new
`_modeReader = modeReader` constructor assignment trips
`prefer_initializing_formals` — the very lint the neighboring
`_offloadIsolate` assignment already carries an `// ignore:` for, for
the same reason (the parameter must stay publicly named while the field
is private). The matching ignore + rationale comment is all this patch
adds. (Same convention as v1.59.1 / v1.60.1 / v1.64.1: the v1.65.0 tag
stays as-is; the clean head ships as 1.65.1.)

One deliberate follow-up to the auto-fix bot's v1.65.0 commit is folded
in: `dart fix` had rewritten the parameter to `this._modeReader`, but a
PRIVATE named parameter cannot be passed from another library — di.dart,
the tasks screen and the tests all construct with `modeReader:` — so
that rewrite would have failed the very gate it was fixing. The explicit
public parameter + assignment + ignore shape is restored (the comment at
the constructor explains why, so a future auto-fix run does not "help"
again); every other dart fix / dart format change from the bot's commit
is kept verbatim.

## v1.65.0 — the OpenCode control mode: full VM control, or just another AI provider

OpenCode Serve was all-or-nothing: the server-side agent always ran with
its full tool loop on the VM, whether the user wanted that or not.
v1.65.0 makes the capability a user choice — Settings (while OpenCode
Serve is the active provider) gains a control-mode selector with two
modes, enforced at the PROTOCOL level, not the prompt level:

- **Full Control** (default) — the session is created with an allow-all
  ruleset applied on top of the agent's rules (the verified OpenCode
  Serve 2.5.1 `POST /api/session` `permissions` field), so the agent
  really drives the VM: shell, files, the works — and nothing can block
  on an "ask" that a headless server has no client to answer. The one
  action 2.5.1 refuses to grant through a blanket allow
  (`artifact_publish`) gets an explicit allow rule for the same reason.
  This is the pre-v1.65.0 behavior, now explicit and config-proof.
- **AI only** — the session carries a deny-all ruleset. The 2.5.1
  server filters every fully-denied action out of the tool catalog
  before the model request is built, so the model is sent ZERO tools
  and the provider behaves exactly like any other LLM provider
  (OpenRouter, Z.AI, ...): plain chat, VM untouched; any hallucinated
  tool call is denied at execution too. Task delegation refuses to run
  in this mode (the record fails fast with "switch the control mode
  back to Full Control"), and the chat-side execution toggle is skipped
  so turns stay plain streamed chats.

Wire fidelity: the ruleset rides the create body in BOTH protocol
generations — `permissions` (the 2.x rule `{action, resource, effect}`)
and `permission` (the 1.x rule `{permission, pattern, action}`) — each
decoder ignores the foreign key, so one body serves both. A mode flip
does not re-permission an existing server session (the update endpoint
is outside the verified digest and the 1.x endpoint only MERGES); the
remembered binding is dropped and the next turn creates a FRESH
session under the new ruleset, exactly like the existing 404 self-heal.
Legacy bindings (pre-v1.65.0 rows, no recorded mode) read as
fullControl, so nothing recreates on upgrade.

## v1.64.1 — the release-gate flake fix: persist-at-start waits for the row, not the clock

The v1.64.0 release gate failed on a single flake (the CI unit shards and the
local full suite were green on the same tree): `persist-at-start (v1.28.0)
a brand-new session appears in the chat list while its run is still in flight`
slept a fixed 80 ms after `send()` and then expected the session row in the
store — on a loaded runner the persist-at-start flush can lose that race.

- The test now polls `ChatStore.listSummaries()` on a bounded 5 s deadline
  instead of sleeping. The asserted property is unchanged and actually
  STRONGER: the LLM call is gated by a `Completer` the test completes only
  afterwards, so the run is provably still in flight the whole time — the
  session row must exist before the run can ever finish. (Same convention as
  v1.59.1 / v1.60.1: the v1.64.0 tag stays as-is; the clean head ships as
  1.64.1.)

## v1.64.0 — the AI works IN the live browser, never opens it

v1.63.0 let the agent push the Live Browser screen open itself
(`browser_live_open`). The verdict came back loud and clear: the user does not
want the AI opening screens on their device — they want the agent to OPERATE
the live browser session in the background, and to see it at work exactly when
THEY choose to open the browser. This release inverts the flow: the AI drives
the very session the Live Browser screen shows — headless and invisible until
the user opens the screen, live on the visible page the moment they do.

- **Auto-provisioned live session** (`browser_session_isolation.dart`): an
  operation targeting the named context `"live"` no longer requires that the
  Live Browser screen was opened first. When the chat's `nctx:<sid>:live` row
  does not exist yet, `_namedSlotKey` / `_navigate` create it on the spot —
  persistent, cap-aware, exactly the row `attachExternalContext` would
  register — so the very first `browser_navigate` with `context: "live"`
  starts the headless live session (cookies + storage hibernate/revive with
  it, across evictions and app restarts). Unknown names other than `"live"`
  keep the honest ArgumentError.
- **The wheel follows the work** (`markAgentActivity`): every browser tool
  call with `context: "live"` now pings the UI side through the bridge. While
  the screen is CLOSED the ping flips the wheel to the AI — headless work IS
  driving — so when the user opens the Live Browser they land on the page the
  agent is already driving and simply watch it work (the prompt bar shows,
  the gate stays open). While the screen is OPEN the ping is a no-op: the
  user's explicit You/AI switch (or `browser_live_control`) governs, and the
  gate keeps protecting a user who is manually browsing. Best-effort by
  contract: a missing/throwing bridge never blocks the operation itself.
- **`browser_live_open` REMOVED** (`tool_defs.dart`, `tool_executor.dart`,
  `live_browser_controller.dart`, `live_browser_bridge.dart`, `di.dart`,
  `home_shell.dart`, `browser_screen.dart`, l10n): the AI can no longer open
  any screen for the user. Gone with it: the `LiveBrowserOpenRequest`
  provider, the HomeShell push listener, the open-waiter machinery
  (supersede/timeout/mode-restore), the `requestedUrl` first-load override
  (the screen now restores the live session's actual last page) and the
  "the AI opened the Live Browser" SnackBar (en/id/es).
- **`browser_live_status` reworked**: the snapshot now describes the SESSION,
  not just the screen — `screen` (open / open in another chat / closed),
  `mode` (the wheel, honest even while closed because it decides what the
  user sees when they open), `session` (owner), `live_session`
  (`visible` / `headless` / `none`), `last_url` + `origin_count` from the
  chat's live row, and a situation-aware `hint` (driving the visible page /
  refused while the user drives / headless keep-going / how to start the
  first session).
- **`browser_live_control` reworked**: `take` / `release` now work with the
  screen closed too — `take` holds the wheel of the headless live session
  (the user opening the screen then watches the AI work), `release` hands it
  back (the user drives the moment they open; the agent's live ops on the
  visible page are refused until it takes the wheel again). A screen
  attached to a different chat is still honestly refused; an empty session
  id still is.
- **System prompt** (tool_defs.dart): the live-browser guideline now teaches
  the model that `context: "live"` IS the live browser experience — headless
  until the user opens the screen, never open (nor claim to be able to open)
  any screen for the user, wheel semantics above, `browser_live_status` to
  report. Every browser tool's `context` parameter documents `"live"`.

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
