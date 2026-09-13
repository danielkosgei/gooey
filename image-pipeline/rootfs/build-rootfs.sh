#!/usr/bin/env bash
# Assembles the rootfs ext4 image: stages a directory (init binary,
# BusyBox, the erlang-shipment release) and formats it directly with
# `mkfs.ext4 -d`, per the task's own suggestion - no loopback mount, no
# root privileges needed, CI-friendly.
#
# Needs a Linux host with e2fsprogs (mkfs.ext4) on PATH - GitHub Actions'
# ubuntu-latest has it preinstalled; this script isn't dockerized like
# init/busybox/kernel's builds because there's nothing to make
# reproducible here beyond "same e2fsprogs behaviour," and requiring
# Docker just to shell out to a tool already on every Linux CI box would
# be pure overhead.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
INIT_BIN="${INIT_BIN:-$OUT_DIR/init}"
BUSYBOX_BIN="${BUSYBOX_BIN:-$OUT_DIR/busybox}"
ERLANG_DIR="${ERLANG_DIR:-$OUT_DIR/erlang}"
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
[ -x "$ERLANG_DIR/bin/erl" ] || { echo "erlang runtime not found at $ERLANG_DIR/bin/erl - run erlang/build.sh first" >&2; exit 1; }
[ -d "$ERLANG_LIBS_DIR" ] || { echo "erlang shared-library closure not found at $ERLANG_LIBS_DIR - run erlang/build.sh first" >&2; exit 1; }
command -v mkfs.ext4 >/dev/null || { echo "mkfs.ext4 not found - install e2fsprogs" >&2; exit 1; }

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
# harmless, explicit belt-and-suspenders symlink.
mkdir -p "$STAGING/sbin" "$STAGING/bin" "$STAGING/proc" "$STAGING/sys" "$STAGING/dev" "$STAGING/tmp" "$STAGING/release"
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

# The Erlang/OTP runtime entrypoint.sh's bare `exec erl` (see
# erlang/Dockerfile and init/src/main.rs's PATH for why "bare" is fine
# here) needs on PATH, plus the small glibc shared-library closure it's
# dynamically linked against - see erlang/build.sh's own comment for why
# this tree isn't statically linked like init/busybox are. $ERLANG_DIR
# already sits at /erlang (erlang/Dockerfile's own --prefix), so it's
# copied in at that same absolute path; $ERLANG_LIBS_DIR mirrors real
# absolute library paths (e.g. lib/x86_64-linux-gnu/libc.so.6,
# lib64/ld-linux-x86-64.so.2) under its own root, so merging it directly
# into $STAGING reproduces those exact paths inside the guest, matching
# what each binary's own ELF headers (DT_NEEDED/PT_INTERP) reference.
cp -a "$ERLANG_DIR" "$STAGING/erlang"
cp -a "$ERLANG_LIBS_DIR/." "$STAGING/"

cp -a "$RELEASE_DIR/." "$STAGING/release/"
chmod +x "$STAGING/release/entrypoint.sh"

content_bytes="$(du -sb "$STAGING" | cut -f1)"
# 25% headroom over staged content for ext4 metadata (inode table,
# block bitmaps), plus a fixed minimum so small releases don't produce
# a filesystem too small for ext4's own bookkeeping to fit in.
size_mb=$(( (content_bytes * 5 / 4 / 1024 / 1024) + 8 ))
# Same `set -e` trap as above: a bare `[ cond ] && action` aborts the
# script when cond is false, which is the common case here (any real
# release staging in well over 16MB worth of ext4-metadata floor).
if [ "$size_mb" -lt 16 ]; then
  size_mb=16
fi

mkdir -p "$OUT_DIR"
rm -f "$OUT_FILE"
# No journal (-O ^has_journal): a real boot showed "EXT4-fs (vda):
# recovery complete" on every single boot - a journal replay running
# even though this is a freshly built, single-boot appliance image
# with no prior crash to recover from. This rootfs is built fresh
# every time and never needs crash-consistency guarantees a
# general-purpose disk would (see docs/design.md #4) - skipping the
# journal removes that replay from the boot-time budget entirely, at
# no real cost for a purpose-built image like this one.
mkfs.ext4 -q -F -O ^has_journal -b 4096 -m 0 -L rootfs -d "$STAGING" "$OUT_FILE" "${size_mb}M"

actual_bytes="$(stat -c%s "$OUT_FILE" 2>/dev/null || stat -f%z "$OUT_FILE")"
sha256sum "$OUT_FILE" | tee "$OUT_FILE.sha256"
echo "rootfs built: $OUT_FILE ($(( actual_bytes / 1024 / 1024 )) MiB, staged content $(( content_bytes / 1024 / 1024 )) MiB)"
