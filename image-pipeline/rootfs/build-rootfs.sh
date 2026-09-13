#!/usr/bin/env bash
# Assembles the rootfs ext4 image: stages a directory (init binary,
# BusyBox, the erlang-shipment release) and formats it directly with
# `mkfs.ext4 -d`, per the task's own suggestion - no loopback mount, no
# root privileges needed, CI-friendly.
#
# Does *not* stage the Erlang/OTP runtime itself - that's
# `build-erts-drive.sh`'s own image, attached to the guest as a second,
# shared block device rather than baked into every per-deployment
# rootfs. See ../docs/design.md §2d/§2e for why: the runtime is the
# same ~37MB of bytes for every single deployed app (same OTP build,
# same trimmed app set), so duplicating it into every app's own image
# multiplies real storage/distribution cost by the number of deployed
# apps for zero benefit - splitting it out means node-agent's
# content-addressed image cache (already sha256-keyed - see
# node-agent/src/image_cache.rs) fetches and stores it exactly once per
# node, however many different apps that node ends up running. This
# script stages the mount point (`/erlang`) init mounts the runtime
# drive onto at boot - see init/src/main.rs.
#
# *Does* still stage the vendored glibc shared-library closure
# (erlang/build.sh's own output, `$ERLANG_LIBS_DIR`) - found via a real
# chroot test, not assumed, that this can't move to the shared drive
# with the rest of the runtime: it gets mounted *at* /erlang, but the
# ELF binaries it serves reference it by *absolute* path from the
# guest's true root (`/lib64/ld-linux-x86-64.so.2`, confirmed via
# `readelf`'s own PT_INTERP output - see build-erts-drive.sh's own
# comment), which only the root filesystem - this one - can ever
# satisfy. Small (~5MB) compared to the ~37MB that *did* move out.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
INIT_BIN="${INIT_BIN:-$OUT_DIR/init}"
BUSYBOX_BIN="${BUSYBOX_BIN:-$OUT_DIR/busybox}"
ERLANG_LIBS_DIR="${ERLANG_LIBS_DIR:-$OUT_DIR/erlang-libs}"
DEBUG=0
OUT_FILE=""
RELEASE_DIR="${RELEASE_DIR:-}"

usage() {
  echo "usage: RELEASE_DIR=<erlang-shipment dir> $0 [--debug] [-o out.ext4]" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --debug) DEBUG=1; shift ;;
    -o) OUT_FILE="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[ -n "$RELEASE_DIR" ] || { echo "RELEASE_DIR is required (a gleam export erlang-shipment output directory)" >&2; usage; }
[ -f "$RELEASE_DIR/entrypoint.sh" ] || { echo "RELEASE_DIR ($RELEASE_DIR) has no entrypoint.sh at its root - doesn't look like an erlang-shipment" >&2; exit 1; }
[ -x "$INIT_BIN" ] || { echo "init binary not found/executable at $INIT_BIN - run init/build.sh first" >&2; exit 1; }
[ -x "$BUSYBOX_BIN" ] || { echo "busybox binary not found/executable at $BUSYBOX_BIN - run busybox/build.sh first" >&2; exit 1; }
[ -d "$ERLANG_LIBS_DIR" ] || { echo "erlang shared-library closure not found at $ERLANG_LIBS_DIR - run erlang/build.sh first" >&2; exit 1; }

if [ -z "$OUT_FILE" ]; then
  # Not `[ "$DEBUG" = 1 ] && echo -debug` inside the substitution: under
  # `set -e`, a bare `cond && action` whose condition is false (the
  # common, non-debug case) makes this *whole statement* exit non-zero,
  # which aborts the script right here. if/else has no such trap.
  if [ "$DEBUG" = 1 ]; then
    OUT_FILE="$OUT_DIR/rootfs-debug.ext4"
  else
    OUT_FILE="$OUT_DIR/rootfs.ext4"
  fi
fi

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

# Kernel default fallback (no `init=` in node-agent's boot_args - see
# node-agent/src/vm_manager.rs) tries /sbin/init first when booting off a
# real root filesystem (not an initramfs, which is the only case /init at
# the filesystem root would be tried instead). /init is kept too, as a
# harmless, explicit belt-and-suspenders symlink. `/erlang` is an empty
# mount point, not staged content - init mounts the shared erts drive
# there at boot (see init/src/main.rs and build-erts-drive.sh).
mkdir -p "$STAGING/sbin" "$STAGING/bin" "$STAGING/proc" "$STAGING/sys" "$STAGING/dev" "$STAGING/tmp" "$STAGING/release" "$STAGING/erlang"
install -m 0755 "$INIT_BIN" "$STAGING/sbin/init"
ln -s sbin/init "$STAGING/init"
install -m 0755 "$BUSYBOX_BIN" "$STAGING/bin/busybox"
chmod 1777 "$STAGING/tmp"

if [ "$DEBUG" = 1 ]; then
  # Full applet set for interactive troubleshooting - an operator reaches
  # this by overriding boot_args to `init=/bin/sh` for a one-off session,
  # not something init.rs itself ever does automatically (see
  # docs/design.md's "no auto-fallback-to-shell" note).
  ( cd "$STAGING/bin" && ./busybox --install -s . )
else
  # `/bin/sh` plus the specific coreutils applets a real
  # `gleam export erlang-shipment` `entrypoint.sh` calls out to -
  # audited by running that exact script (LF line endings, as a real
  # Linux CI export produces) against this exact busybox binary with
  # nothing else on PATH, found via a real bare-metal boot: without
  # `dirname` it fails at `BASE=$(dirname "$0")` with "dirname: not
  # found" (exit 127) before BEAM ever starts. Everything else the
  # script uses (`case`/`set`/`shift`/`exec`/`echo`) is an ash
  # builtin, not a separate applet - adding more than this measured
  # set would just be defconfig's full exposure again, one symlink at
  # a time.
  ln -s busybox "$STAGING/bin/sh"
  ln -s busybox "$STAGING/bin/dirname"
fi

cp -a "$RELEASE_DIR/." "$STAGING/release/"
chmod +x "$STAGING/release/entrypoint.sh"

# The vendored glibc closure (libc/libm/libgcc_s/ld-linux/...) the
# erlang runtime on the *other* drive needs at boot - see this script's
# own module comment for why this specific piece can't move there too.
# $ERLANG_LIBS_DIR mirrors real absolute library paths (e.g.
# lib/x86_64-linux-gnu/libc.so.6, lib64/ld-linux-x86-64.so.2) under its
# own root, so merging it directly into $STAGING reproduces those exact
# paths at the guest's true root, matching what each binary's own ELF
# headers (DT_NEEDED/PT_INTERP) reference - see erlang/Dockerfile's own
# comment on the symlink-chain replication this needs to actually work,
# not just look staged.
cp -a "$ERLANG_LIBS_DIR/." "$STAGING/"

# 16MiB floor: with the erts runtime itself no longer staged here, a real
# release-carrying rootfs is back to init+busybox+release-sized content
# (a few MB to a few tens of MB), well within ext4's own bookkeeping
# floor at this size.
. "$SCRIPT_DIR/lib-mkfs.sh"
build_ext4_image 16
