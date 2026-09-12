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
# docs/design.md).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

FIRECRACKER_VERSION="1.17.0"
FIRECRACKER_SHA256="06094a1108ae9e82aa4c23a775aa92758f53f1175d422270d9d6162cb9ade558"
FIRECRACKER_BIN="$OUT_DIR/firecracker-${FIRECRACKER_VERSION}"

if [ ! -x "$FIRECRACKER_BIN" ]; then
  tmp_tgz="$(mktemp)"
  curl -fsSL -o "$tmp_tgz" \
    "https://github.com/firecracker-microvm/firecracker/releases/download/v${FIRECRACKER_VERSION}/firecracker-v${FIRECRACKER_VERSION}-x86_64.tgz"
  echo "${FIRECRACKER_SHA256}  $tmp_tgz" | sha256sum -c -
  extract_dir="$(mktemp -d)"
  tar xzf "$tmp_tgz" -C "$extract_dir"
  find "$extract_dir" -name 'firecracker-v*-x86_64' -exec install -m 0755 {} "$FIRECRACKER_BIN" \;
  rm -rf "$tmp_tgz" "$extract_dir"
fi

run_dir="$(mktemp -d)"
trap 'rm -rf "$run_dir"' EXIT

boot_once() {
  local n="$1"
  local sock="$run_dir/fc-$n.sock"
  local console_log="$run_dir/console-$n.log"
  rm -f "$sock"

  "$FIRECRACKER_BIN" --api-sock "$sock" >"$console_log" 2>&1 &
  local fc_pid=$!

  # Same readiness race node-agent's own client waits out (see
  # node-agent/src/firecracker.rs's wait_until_ready) - backoff instead
  # of a fixed sleep.
  local waited_ms=0
  while [ ! -S "$sock" ]; do
    sleep 0.005
    waited_ms=$(( waited_ms + 5 ))
    if [ "$waited_ms" -gt 2000 ]; then
      echo "firecracker's API socket never appeared" >&2
      kill "$fc_pid" 2>/dev/null || true
      return 1
    fi
  done

  curl -s --unix-socket "$sock" -X PUT 'http://localhost/boot-source' \
    -H 'Content-Type: application/json' \
    -d "{\"kernel_image_path\":\"$KERNEL\",\"boot_args\":\"console=ttyS0 reboot=k panic=1\"}" \
    -o /dev/null
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/drives/rootfs' \
    -H 'Content-Type: application/json' \
    -d "{\"drive_id\":\"rootfs\",\"path_on_host\":\"$ROOTFS\",\"is_root_device\":true,\"is_read_only\":false}" \
    -o /dev/null
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/machine-config' \
    -H 'Content-Type: application/json' \
    -d '{"vcpu_count":1,"mem_size_mib":128}' \
    -o /dev/null

  local t0
  t0="$(date +%s%N)"
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/actions' \
    -H 'Content-Type: application/json' \
    -d '{"action_type":"InstanceStart"}' \
    -o /dev/null

  local waited_ms=0
  while ! grep -q 'init: booting release' "$console_log" 2>/dev/null; do
    sleep 0.002
    waited_ms=$(( waited_ms + 2 ))
    if [ "$waited_ms" -gt 5000 ]; then
      echo "release never reached init's first log line within 5s - see $console_log" >&2
      kill "$fc_pid" 2>/dev/null || true
      return 1
    fi
  done
  local t1
  t1="$(date +%s%N)"

  kill "$fc_pid" 2>/dev/null || true
  wait "$fc_pid" 2>/dev/null || true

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
  exit 1
fi

echo "OK"
