#!/usr/bin/env bash
# Tier 2 from profile-boot.sh's own header: boots the image once with
# `initcall_debug` added to the kernel cmdline (no rebuild needed -
# it's a plain boot-arg the kernel already supports) and prints the
# slowest initcalls (kernel driver/subsystem init functions) by
# wall-clock duration. Use this when profile-boot.sh's 3-stage
# breakdown points at "the kernel's own boot" as the dominant cost,
# to find out which specific driver/subsystem probe inside that is
# actually slow instead of guessing at the kernel config further.
#
# The initcall_debug boot-arg here is diagnostics-only - never what
# node-agent actually sends (see node-agent/src/vm_manager.rs).
#
# Needs /dev/kvm, same as boot-time-test.sh/profile-boot.sh - skips
# cleanly if absent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-boot.sh
source "$SCRIPT_DIR/lib-boot.sh"

OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
KERNEL="${KERNEL:-$OUT_DIR/vmlinux}"
ROOTFS="${ROOTFS:-$OUT_DIR/rootfs.ext4}"
TOP_N="${TOP_N:-20}"

if [ ! -e /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "SKIP: /dev/kvm not present/accessible in this environment." >&2
  exit 0
fi

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL - run kernel/build.sh first" >&2; exit 1; }
[ -f "$ROOTFS" ] || { echo "no rootfs at $ROOTFS - run rootfs/build-rootfs.sh first" >&2; exit 1; }

ensure_firecracker "$OUT_DIR"

run_dir="$(mktemp -d)"
trap 'rm -rf "$run_dir"' EXIT

sock="$run_dir/fc-initcalls.sock"
console_log="$run_dir/console-initcalls.log"

# loglevel=8 (KERN_DEBUG and above) is not optional here: initcall_debug
# logs at KERN_DEBUG, which the kernel's default console loglevel
# filters out before it ever reaches ttyS0, regardless of
# initcall_debug being set - a real gotcha, not just belt-and-suspenders.
launch_and_configure "$sock" "$console_log" \
  "console=ttyS0 reboot=k panic=1 initcall_debug loglevel=8"
start_instance "$sock"
wait_for_marker "$console_log" 'init: booting release' >/dev/null || { stop_instance; exit 1; }
stop_instance

# Saved unconditionally, before the parsing below - if that pattern
# ever needs adjusting (kernel version drift, different initcall_debug
# wording), this is what to look at, regardless of whether parsing
# below finds anything.
mkdir -p "$OUT_DIR"
cp "$console_log" "$OUT_DIR/last-initcalls-console.log"

# Each completed initcall logs a line like:
#   [    0.123456] initcall acpi_init+0x0/0x1a0 returned 0 after 320 usecs
# Strip the kernel's own "[   x.xxxxxx] " timestamp prefix, then pull
# (usecs, function) pairs: field 2 is the function, field $(NF-1) is
# the usecs count (field layout: initcall <fn> returned <code> after
# <usecs> usecs).
#
# `|| true` on the grep: under `set -o pipefail`, grep matching zero
# lines (a real "no match", not an error - exit 1) makes the whole
# pipeline "fail", which under `set -e` would silently kill the script
# right here, before the -z check below ever gets a chance to print a
# useful message. Same class of trap as rootfs/build-rootfs.sh's own
# `set -e` comments - a legitimate not-found outcome must not look
# like a script bug.
pairs="$(grep 'initcall .* returned .* after .* usecs' "$console_log" \
  | sed -E 's/^\[[^]]*\] //' \
  | awk '{ print $(NF-1), $2 }' || true)"

if [ -z "$pairs" ]; then
  echo "no 'initcall ... returned ... after ... usecs' lines found in the console log - see $OUT_DIR/last-initcalls-console.log" >&2
  exit 1
fi

# Sorted into a variable first, not piped straight into `head`: once
# `head` has read its N lines it closes the pipe, and GNU sort notices
# the write failing and exits non-zero ("write error") - which
# `pipefail` would then treat as this whole pipeline failing, even
# though the data we wanted had already been produced. Command
# substitution reads sort's output to EOF with nothing to cut it off,
# so this side has no such trap; only the harmless final `head` slice
# below reads from an already-materialized string, not a live pipe.
sorted_pairs="$(printf '%s\n' "$pairs" | sort -rn)"

echo "slowest initcalls (top $TOP_N of $(printf '%s\n' "$pairs" | wc -l), by microseconds):"
printf '%s\n' "$sorted_pairs" | head -n "$TOP_N" \
  | awk '{ printf "  %8d usecs  %s\n", $1, $2 }'

total_usecs="$(printf '%s\n' "$pairs" | awk '{ sum += $1 } END { print sum }')"
echo
echo "sum of all initcall durations: $(( total_usecs / 1000 )) ms"
echo "full console log: $OUT_DIR/last-initcalls-console.log"
