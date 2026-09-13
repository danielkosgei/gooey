#!/usr/bin/env bash
# Builds the minimal Erlang/OTP runtime via erlang/Dockerfile and
# extracts it to $OUT_DIR/erlang/ (default: image-pipeline/out/erlang),
# plus the small glibc shared-library closure it needs at runtime to
# $OUT_DIR/erlang-libs/ (computed inside the Dockerfile itself, against
# the same environment the binaries were built in - see its own comment
# on why that matters and why this isn't a static musl build like
# busybox/init).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"

# Bumping OTP: change these two lines together (the tarball is fetched
# from erlang/otp's own GitHub release and verified against this
# checksum inside the Dockerfile build - a mismatch fails the build, it
# never silently uses an unverified download). Get the checksum from
# https://github.com/erlang/otp/releases/download/OTP-<version>/SHA256.txt
# for the version you're bumping to - a real, project-published
# checksum file (unlike busybox's tarball, which has none - see
# busybox/Dockerfile's own note on that gap). Track the same major
# version the rest of this repo pins (OTP 29 - see
# .github/workflows/control-plane.yml and image-pipeline.yml's own
# erlef/setup-beam config) so a release built by CI's `gleam export
# erlang-shipment` (compiled against that OTP) runs against a matching
# runtime here.
OTP_VERSION="29.0.6"
OTP_SHA256="36c89ffdac9d7531c19be0cee34355b167ea95188625d32bee61ebf49ac82afa"

IMAGE_TAG="gooey-erlang-builder:${OTP_VERSION}"

docker build \
  --build-arg "OTP_VERSION=${OTP_VERSION}" \
  --build-arg "OTP_SHA256=${OTP_SHA256}" \
  -t "$IMAGE_TAG" \
  "$SCRIPT_DIR"

mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/erlang" "$OUT_DIR/erlang-libs"
container_id="$(docker create "$IMAGE_TAG")"
trap 'docker rm -f "$container_id" >/dev/null' EXIT
docker cp "$container_id:/out/erlang" "$OUT_DIR/erlang"
docker cp "$container_id:/out/erlang-libs" "$OUT_DIR/erlang-libs"

lib_count="$(find "$OUT_DIR/erlang-libs" -type f | wc -l)"
echo "erlang runtime built: $OUT_DIR/erlang ($(du -sh "$OUT_DIR/erlang" | cut -f1)), $lib_count vendored shared libraries ($(du -sh "$OUT_DIR/erlang-libs" | cut -f1))"

# Sanity check, not just a size report: `erl -eval` is exactly how
# entrypoint.sh invokes the release (see init/src/main.rs's module
# comment) - if this fails here, staging it into the rootfs and only
# finding out at boot would waste a full image build + KVM boot cycle
# to learn the same thing. Runs inside a bare Debian container with
# *only* $OUT_DIR/erlang and the vendored libs on top - not this
# build's own toolchain-laden image - so a pass here means the vendored
# closure is actually complete, not accidentally propped up by
# libraries this build container happens to also have installed.
docker run --rm \
  -v "$OUT_DIR/erlang:/erlang:ro" \
  -v "$OUT_DIR/erlang-libs:/erlang-libs:ro" \
  debian:bookworm-slim@sha256:88200866dfff7ea7f5cbcb6ec7c8a701889efe6fe859fe64d6990e4b07ea4171 \
  sh -c 'cp -a /erlang-libs/. / && /erlang/bin/erl -noshell -eval "io:format(\"erlang runtime OK~n\"), halt(0)."'
