#!/usr/bin/env bash
# Rebuilds an already-built rootfs.ext4 with a different release in
# /release - everything else (init, busybox, the vendored glibc closure)
# is carried over byte for byte. For verification jobs that need a real,
# bootable image around a test release without rebuilding init/busybox/
# erlang from scratch (see node-agent/verify-hot-upgrade.sh).
#
# Unpacks the base image with `debugfs rdump` and repacks it with the
# same `mkfs.ext4 -d` path build-rootfs.sh uses - no loop mount, no root.
#
# usage: RELEASE_DIR=<erlang-shipment dir> swap-release.sh <base.ext4> <out.ext4>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_IMAGE="${1:-}"
OUT_FILE="${2:-}"
RELEASE_DIR="${RELEASE_DIR:-}"

[ -n "$BASE_IMAGE" ] && [ -n "$OUT_FILE" ] || { echo "usage: RELEASE_DIR=<dir> $0 <base.ext4> <out.ext4>" >&2; exit 1; }
[ -f "$BASE_IMAGE" ] || { echo "no base image at $BASE_IMAGE" >&2; exit 1; }
[ -f "$RELEASE_DIR/entrypoint.sh" ] || { echo "RELEASE_DIR ($RELEASE_DIR) has no entrypoint.sh at its root" >&2; exit 1; }
command -v debugfs >/dev/null || { echo "debugfs not found - install e2fsprogs" >&2; exit 1; }

UNPACK="$(mktemp -d)"
trap 'rm -rf "$UNPACK"' EXIT

# `rdump / DIR` would need a name for the root itself, so dump each
# top-level entry instead.
entries="$(debugfs -R "ls -p /" "$BASE_IMAGE" 2>/dev/null | awk -F/ 'NF > 5 && $6 != "." && $6 != ".." && $6 != "lost+found" { print $6 }')"
[ -n "$entries" ] || { echo "could not list $BASE_IMAGE" >&2; exit 1; }
for entry in $entries; do
  debugfs -R "rdump /$entry $UNPACK" "$BASE_IMAGE" >/dev/null 2>&1
done
[ -x "$UNPACK/sbin/init" ] || { echo "unpacked image has no /sbin/init - not an image-pipeline rootfs?" >&2; exit 1; }

rm -rf "$UNPACK/release"
mkdir -p "$UNPACK/release"
cp -a "$RELEASE_DIR/." "$UNPACK/release/"
chmod +x "$UNPACK/release/entrypoint.sh"
chmod 1777 "$UNPACK/tmp"

STAGING="$UNPACK"
. "$SCRIPT_DIR/lib-mkfs.sh"
build_ext4_image 16
