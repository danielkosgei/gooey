#!/usr/bin/env bash
# Assembles the shared Erlang/OTP runtime drive: stages erlang/build.sh's
# runtime tree (*not* its vendored glibc closure - see below) and
# formats it directly with `mkfs.ext4 -d`, the same no-loopback-mount,
# no-root-needed approach build-rootfs.sh already uses (see lib-mkfs.sh,
# shared by both).
#
# This is a *separate* image from rootfs.ext4 deliberately: the runtime
# is the same ~37MB of bytes for every deployed app (same OTP build,
# same trimmed app set - see ../docs/design.md §2d), so every
# deployment's own rootfs.ext4 duplicating a full copy of it multiplies
# real storage/distribution cost by however many apps are deployed, for
# zero benefit. Firecracker attaches this as a second, read-only block
# device every VM shares identically (see
# node-agent/src/vm_manager.rs's `configure_and_start`), and node-agent's
# already-sha256-content-addressed image cache
# (node-agent/src/image_cache.rs) fetches and stores it exactly once per
# node regardless of how many different apps that node runs - see
# ../docs/design.md §2e for the full reasoning and measured numbers.
#
# The vendored glibc closure (`erlang-libs/`) does *not* live here, even
# though it's just as shareable in principle - it stays in
# rootfs.ext4 instead (see build-rootfs.sh's own comment). Found via a
# real chroot test, not assumed: this drive gets mounted *at* /erlang
# (see init/src/main.rs's `mount_erlang_drive`), so anything staged here
# only ever appears under that guest path - but the ELF binaries this
# closure serves reference it by *absolute* path from the guest's true
# root (`/lib64/ld-linux-x86-64.so.2`, not `/erlang/lib64/...` -
# confirmed via `readelf`'s own PT_INTERP output), which only the root
# filesystem can ever satisfy. A second, non-root mount structurally
# cannot place files at the guest's real root - there's no such thing as
# "shared but also at the true root" for this closure, so it has to stay
# per-deployment.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
ERLANG_DIR="${ERLANG_DIR:-$OUT_DIR/erlang}"
OUT_FILE="${1:-$OUT_DIR/erts-drive.ext4}"

[ -x "$ERLANG_DIR/bin/erl" ] || { echo "erlang runtime not found at $ERLANG_DIR/bin/erl - run erlang/build.sh first" >&2; exit 1; }

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

# $ERLANG_DIR's *contents* (the trailing /. matters - not the directory
# itself), so this drive's own root already looks like /erlang once
# mounted there, rather than nesting an extra "erlang/" level under the
# mount point. The `erl`/`erlc`/... wrapper scripts under it have
# ROOTDIR=/erlang/lib/erlang baked in at build time (erlang/build.sh's
# own --prefix), so this only actually works when the guest's mount
# point matches exactly - see init/src/main.rs's `ERLANG_MOUNT_POINT`.
cp -a "$ERLANG_DIR/." "$STAGING/"

# 32MiB floor: this image is ~37MB of real content on its own (see
# ../docs/design.md §4), so the 25%-headroom calculation in
# build_ext4_image already dominates - the floor only matters if a
# future, much smaller trim ever needs it, same defensive-floor
# rationale build-rootfs.sh's own 16MiB has.
. "$SCRIPT_DIR/lib-mkfs.sh"
build_ext4_image 32
