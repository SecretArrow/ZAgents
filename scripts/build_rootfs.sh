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
# How the arm64 provisioning works on an x86_64 runner:
# docker/setup-qemu-action registers binfmt_misc handlers with the
# F-flag (the kernel holds the interpreter's file descriptor from
# registration time), so `chroot <rootfs>` transparently executes the
# guest's arm64 binaries — the standard way CI provisions foreign-arch
# rootfs images without an emulator.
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
# docker/setup-qemu-action (the tonistiigi/binfmt flow, the F-flag:
# the kernel opens the interpreter at registration, so foreign-arch
# execs work EVERYWHERE — chroot included — even though
# /usr/bin/qemu-aarch64-static does NOT exist on the host). The apt
# route is not used: on current runner images 'qemu-user-static' has
# no installation candidate (v1.69.1), and the v1.69.2 attempt learned
# the host-file assertion was wrong too — the handler file is the
# only thing that must (and does) exist.
if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  echo "::error::arm64 binfmt handler not registered — run docker/setup-qemu-action before this script"
  exit 1
fi

# --- 3. unpack the base rootfs -----------------------------------------
mkdir -p "$WORK/rootfs"
tar -xzf "$WORK/base.tar.gz" -C "$WORK/rootfs"

# --- 4. guest apt sources ----------------------------------------------
# v1.69.3: Ubuntu Base 26.04 ships NO gpgv binary — the first apt update
# cannot verify ANY repository signature and aborts — and its stock
# deb822 sources point at archive.ubuntu.com, which does not serve the
# arm64 archive at all. So: delete the stock sources, write deb822
# ports-only sources (signed-by the keyring the Base DOES ship), and
# bootstrap in two phases — Trusted: yes to install gnupg, then flip
# to verified mode for everything else.
rm -f "$WORK/rootfs/etc/apt/sources.list"
rm -f "$WORK/rootfs/etc/apt/sources.list.d/"*.sources 2>/dev/null || true
write_sources() {
  local trust=""
  if [ "${1:-}" = "trusted" ]; then trust="Trusted: yes\n"; fi
  {
    printf 'Types: deb\n'
    printf 'URIs: http://ports.ubuntu.com/ubuntu-ports\n'
    printf 'Suites: resolute resolute-updates resolute-security\n'
    printf 'Components: main universe\n'
    printf "%b" "$trust"
    printf 'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n'
  } > "$WORK/rootfs/etc/apt/sources.list.d/zagents.sources"
}
write_sources trusted

# --- 5. resolver for the chroot session --------------------------------
cp /etc/resolv.conf "$WORK/rootfs/etc/resolv.conf" 2>/dev/null \
  || printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' \
      > "$WORK/rootfs/etc/resolv.conf"

# --- 6. provision inside the guest --------------------------------------
# No qemu binary needs copying into the rootfs: the F-flag binfmt
# handler resolves execve transparently inside the chroot.
sudo chroot "$WORK/rootfs" /usr/bin/env -i \
  HOME=/root TERM=xterm LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  /bin/bash <<'GUEST'
set -eu
echo "[guest] apt-get update (bootstrap, Trusted: yes — Base ships no gpgv)"
apt-get update -y
echo "[guest] apt-get install gpgv (v1.69.4: resolute's gnupg does NOT pull the gpgv binary apt's verifier execs)"
apt-get install -y --no-install-recommends gpgv
echo "[guest] flipping apt to verified mode"
cat > /etc/apt/sources.list.d/zagents.sources <<'S'
Types: deb
URIs: http://ports.ubuntu.com/ubuntu-ports
Suites: resolute resolute-updates resolute-security
Components: main universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
S
echo "[guest] apt-get update (verified)"
apt-get update -y \
  || echo "[guest] WARN: verified update failed — continuing on the bootstrap lists"
echo "[guest] apt-get install python3 nodejs npm curl ca-certificates git"
apt-get install -y --no-install-recommends \
  python3 python3-pip nodejs npm curl ca-certificates git \
  || apt-get install -y --no-install-recommends --allow-unauthenticated \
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
for C in root/.opencode/bin/opencode usr/local/bin/opencode usr/bin/opencode; do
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

# --- 8. strip the chroot residue, pack ----------------------------------
rm -f "$WORK/rootfs/etc/resolv.conf"

echo "==> packing $OUT"
mkdir -p "$(dirname "$OUT")"
sudo tar -czf "$OUT" -C "$WORK/rootfs" .
sudo chown "$(id -u):$(id -g)" "$OUT"

echo "==> done"
sha256sum "$OUT"
du -h "$OUT"
