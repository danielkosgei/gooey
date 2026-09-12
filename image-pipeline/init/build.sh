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

# Anything other than a plain statically linked, non-PIE executable is
# a silent boot failure here, not a build error: a dynamically linked
# init makes the kernel fall through past it to the next init
# candidate with no error printed for *why*, and a static *PIE* build
# segfaulted at address 0 within a few instructions of process start
# (both found via real KVM boot tests, not guessed - see
# .cargo/config.toml's own comment on both). Require the positive
# case ("statically linked", not just "not dynamically linked") so
# either regression is caught here, at build time, where it's loud -
# not silently at boot.
file_output="$(file "$OUT_DIR/init")"
if ! grep -q "statically linked" <<<"$file_output" || grep -qi "pie" <<<"$file_output"; then
  echo "FAIL: $OUT_DIR/init must be a plain statically linked, non-PIE executable (see .cargo/config.toml)" >&2
  echo "$file_output" >&2
  exit 1
fi

sha256sum "$OUT_DIR/init" | tee "$OUT_DIR/init.sha256"
echo "init built: $OUT_DIR/init ($(du -h "$OUT_DIR/init" | cut -f1))"
