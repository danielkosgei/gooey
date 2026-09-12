#!/usr/bin/env bash
# Builds the microVM kernel via kernel/Dockerfile and extracts vmlinux to
# $OUT_DIR (default: image-pipeline/out/). Reproducible: every input that
# affects the output (Debian base image digest, kernel source version +
# checksum, kernel config) is pinned in this script or checked into this
# directory - see docs/design.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"

# Bumping the kernel: change these two lines together (the tarball is
# fetched from cdn.kernel.org and verified against this checksum inside
# the Dockerfile build - a mismatch fails the build, it never silently
# uses an unverified download). Get the checksum from
# https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc for the
# version you're bumping to.
KERNEL_VERSION="6.1.187"
KERNEL_SHA256="1b6e798aeaa708ca670a426ad5a6c86dc2237b8e59e8822876976c383873642b"

IMAGE_TAG="gooey-kernel-builder:${KERNEL_VERSION}"

docker build \
  --build-arg "KERNEL_VERSION=${KERNEL_VERSION}" \
  --build-arg "KERNEL_SHA256=${KERNEL_SHA256}" \
  -t "$IMAGE_TAG" \
  "$SCRIPT_DIR"

mkdir -p "$OUT_DIR"
container_id="$(docker create "$IMAGE_TAG")"
trap 'docker rm -f "$container_id" >/dev/null' EXIT
docker cp "$container_id:/out/vmlinux" "$OUT_DIR/vmlinux"

sha256sum "$OUT_DIR/vmlinux" | tee "$OUT_DIR/vmlinux.sha256"
echo "kernel built: $OUT_DIR/vmlinux ($(du -h "$OUT_DIR/vmlinux" | cut -f1))"
