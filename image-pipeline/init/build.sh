#!/usr/bin/env bash
# Builds the init binary via init/Dockerfile and extracts it to
# $OUT_DIR/init (default: image-pipeline/out/).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
IMAGE_TAG="gooey-init-builder:1.98.1"

docker build -t "$IMAGE_TAG" "$SCRIPT_DIR"

mkdir -p "$OUT_DIR"
container_id="$(docker create "$IMAGE_TAG")"
trap 'docker rm -f "$container_id" >/dev/null' EXIT
docker cp "$container_id:/out/init" "$OUT_DIR/init"
chmod +x "$OUT_DIR/init"

sha256sum "$OUT_DIR/init" | tee "$OUT_DIR/init.sha256"
echo "init built: $OUT_DIR/init ($(du -h "$OUT_DIR/init" | cut -f1))"
