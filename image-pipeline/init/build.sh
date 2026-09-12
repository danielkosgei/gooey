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

# A dynamically linked init is a silent boot failure, not a build
# error: the kernel just falls through past it to the next init
# candidate with no error printed for *why* (found via a real KVM boot
# test - see .cargo/config.toml's own comment on the exact linker
# substitution that caused it once already). Catch it here, at build
# time, where it's loud.
if file "$OUT_DIR/init" | grep -q "dynamically linked"; then
  echo "FAIL: $OUT_DIR/init is dynamically linked - it needs to be fully static (see .cargo/config.toml)" >&2
  file "$OUT_DIR/init" >&2
  exit 1
fi

sha256sum "$OUT_DIR/init" | tee "$OUT_DIR/init.sha256"
echo "init built: $OUT_DIR/init ($(du -h "$OUT_DIR/init" | cut -f1))"
