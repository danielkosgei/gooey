#!/usr/bin/env bash
# Boots the built image for real against a real firecracker binary and
# measures wall-clock time from VM start (the InstanceStart API call) to
# init's first console log line, over several runs. Needs /dev/kvm - not
# available in every environment (this pipeline was developed without it,
# see ../docs/design.md), so this skips cleanly with a clear message
# rather than failing the build when it's absent, and CI (which does have
# it - see .github/workflows/image-pipeline.yml) is what actually proves
# the <300ms target on real hardware.
#
# What this measures: kernel decompression/init through init's own first
# log line ("init: booting release") - i.e. up to the point the release
# is about to start, matching how the task's boot-time target is framed
# (VM boot, not full BEAM/ERTS/application readiness, which is a
# separate, likely tighter constraint worth its own measurement - see
# docs/design.md). If the median is over target, profile-boot.sh breaks
# this same window down into stages instead of just re-measuring it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-boot.sh
source "$SCRIPT_DIR/lib-boot.sh"

OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
KERNEL="${KERNEL:-$OUT_DIR/vmlinux}"
ROOTFS="${ROOTFS:-$OUT_DIR/rootfs.ext4}"
RUNS="${RUNS:-5}"
TARGET_MS=300

if [ ! -e /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "SKIP: /dev/kvm not present/accessible in this environment - cannot boot a real microVM here." >&2
  echo "      (see docs/design.md: this pipeline was developed without KVM access; run this on" >&2
  echo "      real KVM hardware or a KVM-enabled CI runner to actually verify the <300ms target)" >&2
  exit 0
fi

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL - run kernel/build.sh first" >&2; exit 1; }
[ -f "$ROOTFS" ] || { echo "no rootfs at $ROOTFS - run rootfs/build-rootfs.sh first" >&2; exit 1; }

ensure_firecracker "$OUT_DIR"

run_dir="$(mktemp -d)"
trap 'rm -rf "$run_dir"' EXIT

boot_once() {
  local n="$1"
  local sock="$run_dir/fc-$n.sock"
  local console_log="$run_dir/console-$n.log"

  launch_and_configure "$sock" "$console_log" || return 1

  local t0
  t0="$(date +%s%N)"
  start_instance "$sock"

  local t1
  t1="$(wait_for_marker "$console_log" 'init: booting release')" || { stop_instance; return 1; }

  stop_instance
  echo $(( (t1 - t0) / 1000000 ))
}

echo "warm-up run (discarded - cold page cache for kernel/rootfs files)..."
boot_once "warmup" >/dev/null || { echo "warm-up boot failed" >&2; exit 1; }

declare -a times
for i in $(seq 1 "$RUNS"); do
  ms="$(boot_once "$i")"
  echo "run $i: ${ms} ms"
  times+=("$ms")
done

mapfile -t sorted < <(printf '%s\n' "${times[@]}" | sort -n)
min="${sorted[0]}"
median="${sorted[$(( RUNS / 2 ))]}"
max="${sorted[$(( RUNS - 1 ))]}"

echo "boot time over $RUNS runs: min=${min}ms median=${median}ms max=${max}ms (target: <${TARGET_MS}ms)"

if [ "$median" -ge "$TARGET_MS" ]; then
  echo "FAIL: median boot time ${median}ms exceeds the ${TARGET_MS}ms target" >&2
  echo "      run profile-boot.sh to see where the time actually goes" >&2
  exit 1
fi

echo "OK"
