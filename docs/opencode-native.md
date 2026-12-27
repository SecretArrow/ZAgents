# OpenCode Native — the embedded Ubuntu machine (v1.68.0)

OpenCode Native is an AI provider with a **real Linux machine inside the
app**: an Ubuntu 26.04 LTS (arm64) userland executed through proot — the
same ptrace-based, no-root technique Termux and proot-distro proved on
stock Android — provisioned with **python3, nodejs, npm and the opencode
CLI**, and finishing with `opencode serve` listening on
`127.0.0.1:4097` so the app's whole existing OpenCode stack (chat,
execution mode, control modes, VM tools, tasks, live model picker) speaks
to a server that physically lives inside the app process tree.

No Termux, no PC, no paired server, no root.

## Why proot works here (and what the guards are)

* **W^X (Android 10+):** apps may not `exec()` files in their data
  directory. The proot executable and its loaders therefore ride INSIDE
  the APK as `jniLibs/arm64-v8a/libproot.so`, `libproot-loader.so`,
  `libproot-loader-m32.so`; PackageManager extracts them into
  `nativeLibraryDir` with the execute bit. This is the same packaging
  trick as `libllamaserver.so` (Local AI) and needs the same two guards
  in `android/app/build.gradle.kts`: `useLegacyPackaging = true`
  (extract at install) and `keepDebugSymbols` (AGP's strip pass
  corrupts executables masquerading as .so).
* **ptrace:** proot traces its children and emulates their syscalls —
  running guest ELF files without the kernel's `execve`, so the
  extracted rootfs (plain app-data files) is executable from the guest's
  point of view. The Android runtime normally allows apps to ptrace
  their own child processes, which is why no root is needed.
* **Loaders:** proot needs a loader binary to bootstrap guests. The
  runtime points `PROOT_LOADER` / `PROOT_LOADER_32` at the APK copies —
  no loader ever gets extracted into non-executable app storage.

## Provenance (everything pinned + verified)

| Piece | Source | Integrity |
| --- | --- | --- |
| proot + loaders (arm64) | `github.com/ahmed-alnassif/proot` release `v26.10.08-a179d3e` (Android NDK r29 build, statically linked talloc) | SHA-256 checked by `release.yml` at build time; ARM-aarch64 ELF check; APK-contents check after the build |
| Ubuntu rootfs | `cdimage.ubuntu.com/ubuntu-base/releases/resolute/release/ubuntu-base-26.04.1-base-arm64.tar.gz` (official Ubuntu Base, 33 MB) | SHA-256 `5a1906…19fd` from the release's SHA256SUMS, verified by the runtime before extraction |
| opencode CLI | official installer `https://opencode.ai/install` (npm `opencode-ai@latest` fallback) | installed inside the guest on first boot |
| python3 + nodejs + npm | Ubuntu 26.04 apt archive | installed inside the guest on first boot |

The URLs and digests are constants in
`lib/services/opencode_native_runtime.dart` (`kRootfsUrl`, `kRootfsSha256`)
and in `.github/workflows/release.yml`.

## Life of the machine

1. **Install (Settings → OpenCode Native → Install).** Downloads the
   rootfs with live progress, verifies the digest, extracts it under
   `<app documents>/opencode-native/rootfs` (path-escape-safe), restores
   exec bits (chunked `chmod a+x` through `/system/bin/chmod` — dart:io
   has no chmod), generates the serve password and writes it into the
   "OpenCode Native" provider preset's apiKey.
2. **First start.** Writes `/etc/resolv.conf` from the DNS servers the
   `zagents/native` channel reports (public fallbacks keep apt working),
   drops the idempotent `/root/.zagents/boot.sh`, then launches:

   ```
   libproot.so --kill-on-exit --link2symlink \
     -r <rootfs> -b /dev -b /proc -b /sys -0 \
     /bin/sh /root/.zagents/boot.sh
   ```

   The boot script runs once: `apt-get update`, installs
   `python3 python3-pip nodejs npm curl ca-certificates git`, installs
   the opencode CLI, marks `/root/.zagents/provisioned`, and then
   `exec`s `opencode serve --port 4097 --hostname 127.0.0.1`. Its log
   lines stream into the Settings card ("Boot log" expansion).
3. **Every later start** skips provisioning (marker file) and boots to
   serving in seconds. Readiness is polled on `/api/info` with Basic
   auth (`opencode:<generated password>`).
4. **Stop / Uninstall.** Stop kills the proot tree (`--kill-on-exit`
   takes the traced children down). Uninstall deletes the whole
   environment (~700 MB freed) after a confirmation dialog.

## Auto-start

`OpenCodeNativeClient` (the chat transport for the
`LlmEngine.opencodeNative` engine) awaits
`OpenCodeNativeRuntime.ensureReady()` before every completion: running →
no-op, installed-but-stopped → boot, not installed → descriptive error
telling the user which Settings button to press. The tasks screen does
the same before its first run, and the model picker's catalog fetch
routes to `/api/model` like any OpenCode endpoint.

## Port layout

| Server | Port | Who starts it |
| --- | --- | --- |
| OpenCode Serve (paired) | 4096 | the user's external `opencode serve` |
| OpenCode Native (embedded) | 4097 | the app itself |

Both presets can coexist; each keeps its own password.

## Limits (honest)

* **arm64-v8a only** — the proot trio ships for aarch64; other ABIs
  fail with a clear message instead of booting broken.
* **First boot takes minutes** on slow networks (apt + opencode
  download) — the log tail keeps it visible; later boots are instant.
* **proot I/O overhead** — syscalls are ptrace-translated; CPU-bound
  code runs near native speed, heavy file I/O is slower.
* The guest shares the host's network namespace (no VPN separation);
  DNS comes from the written `/etc/resolv.conf`.
* The guest filesystem lives in app storage: uninstalling the APP or
  clearing its data removes the machine (chats are untouched).

## Testing

`test/unit/opencode_native_runtime_test.dart` drives the whole lifecycle
against fakes (downloader, launcher, prober, native info, install dir,
password): pinned sources, install state machine, proot argv/env/boot
script, failure modes, busy guard, `ensureReady` semantics. The settings
widget suite covers the new Settings section, and the provider-order /
engine-routing / catalog tests were extended for the new preset.
