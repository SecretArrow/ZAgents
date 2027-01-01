#!/usr/bin/env bash
# Prepares the LIVE OpenCode Native test environment on an x86_64 host.
#
# Extracts the real bundle + proot from the newest published arm64 APK
# in /home/z/my-project/download, unpacks the rootfs once (the Dart
# test unpacks its own copy), and installs a userspace qemu-aarch64
# (no root needed: apt-get download + dpkg-deb -x).
#
# Then run:
#   OCN_LIVE=1 flutter test test/live/opencode_native_live_test.dart
set -euo pipefail

APK="$(ls -t /home/z/my-project/download/ZAgents-*-arm64-v8a.apk | head -n 1)"
LIVE_DIR="${OCN_LIVE_DIR:-/tmp/ocn-live}"
QEMU_DIR="${QEMU_DIR:-/tmp/qemu-user}"

echo "APK: $APK"
mkdir -p "$LIVE_DIR"
python3 - "$APK" "$LIVE_DIR" <<'PY'
import sys, zipfile
apk, out = sys.argv[1], sys.argv[2]
z = zipfile.ZipFile(apk)
for name in ('libzagents-rootfs.so', 'libproot.so', 'libproot-loader.so'):
    data = z.read(f'lib/arm64-v8a/{name}')
    open(f'{out}/{name}', 'wb').write(data)
    print(f'{name}: {len(data)/1048576:.1f} MB')
PY

if [ ! -x "$QEMU_DIR/usr/bin/qemu-aarch64" ]; then
  echo "installing qemu-user (userspace, no root)..."
  cd /tmp
  apt-get download qemu-user
  mkdir -p "$QEMU_DIR"
  dpkg-deb -x qemu-user_*.deb "$QEMU_DIR"
  rm -f qemu-user_*.deb
  chmod +x "$QEMU_DIR/usr/bin/qemu-aarch64"
fi
"$QEMU_DIR/usr/bin/qemu-aarch64" --version | head -n 1

echo "unpacking the rootfs (reference copy)..."
if [ ! -d "$LIVE_DIR/rootfs/usr" ]; then
  mkdir -p "$LIVE_DIR/rootfs"
  tar -xzf "$LIVE_DIR/libzagents-rootfs.so" -C "$LIVE_DIR/rootfs"
fi
du -sh "$LIVE_DIR/rootfs"
echo "LIVE environment ready: $LIVE_DIR"
