#!/usr/bin/env bash
# Builds the static BusyBox binary via busybox/Dockerfile and extracts it
# to $OUT_DIR/busybox (default: image-pipeline/out/).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
IMAGE_TAG="gooey-busybox-builder:1.38.0"

docker build -t "$IMAGE_TAG" "$SCRIPT_DIR"

mkdir -p "$OUT_DIR"
container_id="$(docker create "$IMAGE_TAG")"
trap 'docker rm -f "$container_id" >/dev/null' EXIT
docker cp "$container_id:/out/busybox" "$OUT_DIR/busybox"
chmod +x "$OUT_DIR/busybox"

sha256sum "$OUT_DIR/busybox" | tee "$OUT_DIR/busybox.sha256"
echo "busybox built: $OUT_DIR/busybox ($(du -h "$OUT_DIR/busybox" | cut -f1))"
