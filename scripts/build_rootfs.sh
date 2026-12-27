#!/usr/bin/env bash
# v1.69.0 — builds the PRE-PROVISIONED rootfs that is BUNDLED into the APK.
#
# What this produces: a .tar.gz of an Ubuntu 26.04.1 arm64 userland that
# already CONTAINS python3 + pip + nodejs + npm + curl + git + the opencode
# CLI, with apt caches cleaned and the runtime's provisioning stamp written.
# release.yml drops the result into jniLibs/arm64-v8a/libzagents-rootfs.so
# (the same native-lib trick the proot trio and libllamaserver ride), so the
# app's OpenCode Native install becomes a pure OFFLINE unpack: no download,
# no apt, no opencode.ai fetch at first start.
#
# How the arm64 provisioning works on an x86_64 runner: qemu-user-static
# registers binfmt handlers, so `chroot <rootfs>` transparently executes the
# guest's arm64 binaries with qemu-aarch64-static — the standard way CI
# provisions foreign-arch rootfs images without an emulator.
#
# Cache contract (release.yml): the output is keyed by the hash of THIS
# script, so any recipe change rebuilds the image.
#
# Usage: build_rootfs.sh <output.tar.gz>

set -euo pipefail

OUT="${1:?usage: build_rootfs.sh <output.tar.gz>}"

# Same pinned source the app's download fallback uses (the constants in
# lib/services/opencode_native_runtime.dart): official Ubuntu Base 26.04.1
# LTS arm64 + its SHA-256 from the release SHA256SUMS.
ROOTFS_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/resolute/release/ubuntu-base-26.04.1-base-arm64.tar.gz"
ROOTFS_SHA256="5a1906794ced63a71a8119c3f211ef5f0bbe0a243001b4bbd41fdf80c5b219fd"

WORK="$(mktemp -d /tmp/zagents-rootfs.XXXXXX)"
cleanup() { sudo rm -rf "$WORK"; }
trap cleanup EXIT

echo "==> workspace: $WORK"

# --- 1. fetch + verify the base rootfs --------------------------------
curl -fsSL -o "$WORK/base.tar.gz" "$ROOTFS_URL"
echo "$ROOTFS_SHA256  $WORK/base.tar.gz" | sha256sum --check

# --- 2. qemu binfmt for the arm64 guest --------------------------------
# release.yml registers the arm64 binfmt handler with
# docker/setup-qemu-action (the tonistiigi/binfmt flow, which also drops
# the qemu-aarch64-static binary into the host's /usr/bin). The apt
# route is NOT used: on current runner images 'qemu-user-static' often
# has no installation candidate (v1.69.1 learned this the hard way).
if [ ! -f /usr/bin/qemu-aarch64-static ]; then
  echo "::error::/usr/bin/qemu-aarch64-static missing — run docker/setup-qemu-action before this script"
  exit 1
fi
if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  echo "::error::arm64 binfmt handler not registered — run docker/setup-qemu-action before this script"
  exit 1
fi

# --- 3. unpack the base rootfs -----------------------------------------
mkdir -p "$WORK/rootfs"
tar -xzf "$WORK/base.tar.gz" -C "$WORK/rootfs"

# --- 4. guest apt sources (Base ships none) ----------------------------
# ports.ubuntu.com is the arm64 archive; main + universe (nodejs/npm live
# in universe on recent Ubuntu).
cat > "$WORK/rootfs/etc/apt/sources.list" <<'SOURCES'
deb http://ports.ubuntu.com/ubuntu-ports resolute main universe
deb http://ports.ubuntu.com/ubuntu-ports resolute-updates main universe
SOURCES

# --- 5. resolver for the chroot session --------------------------------
cp /etc/resolv.conf "$WORK/rootfs/etc/resolv.conf" 2>/dev/null \
  || printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' \
      > "$WORK/rootfs/etc/resolv.conf"

# --- 6. provision inside the guest --------------------------------------
sudo cp /usr/bin/qemu-aarch64-static "$WORK/rootfs/usr/bin/"
sudo chroot "$WORK/rootfs" /usr/bin/env -i \
  HOME=/root TERM=xterm LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  /bin/bash <<'GUEST'
set -eu
echo "[guest] apt-get update"
apt-get update -y
echo "[guest] apt-get install python3 nodejs npm curl ca-certificates git"
apt-get install -y --no-install-recommends \
  python3 python3-pip nodejs npm curl ca-certificates git
echo "[guest] installing the opencode CLI (official installer)"
curl -fsSL https://opencode.ai/install | bash \
  || npm install -g opencode-ai@latest
echo "[guest] writing the provisioning stamp + cleaning caches"
mkdir -p /root/.zagents
touch /root/.zagents/provisioned
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /root/.cache/*
GUEST

# --- 7. hard gate: the bundle is useless if anything is missing --------
echo "==> verifying the provisioned tree"
GUEST_OC=""
for C in root/.opencode/bin/opencode usr/local/bin/opencode; do
  if [ -e "$WORK/rootfs/$C" ]; then GUEST_OC="$C"; break; fi
done
if [ -z "$GUEST_OC" ]; then
  echo "::error::opencode CLI missing from the provisioned rootfs"
  exit 1
fi
for F in "$GUEST_OC" usr/bin/python3 usr/bin/node \
         usr/bin/npm root/.zagents/provisioned; do
  if [ ! -e "$WORK/rootfs/$F" ]; then
    echo "::error::bundled rootfs missing $F"
    exit 1
  fi
done

# --- 8. strip the chroom, pack -----------------------------------------
sudo rm -f "$WORK/rootfs/usr/bin/qemu-aarch64-static"
rm -f "$WORK/rootfs/etc/resolv.conf"

echo "==> packing $OUT"
mkdir -p "$(dirname "$OUT")"
sudo tar -czf "$OUT" -C "$WORK/rootfs" .
sudo chown "$(id -u):$(id -g)" "$OUT"

echo "==> done"
sha256sum "$OUT"
du -h "$OUT"
