#!/usr/bin/env bash
# Boots the image once and breaks down where boot time actually goes,
# using markers already present in kernel/Firecracker console output -
# no new instrumentation, no kernel rebuild. This is the cheap first
# step before reaching for `initcall_debug` (a boot-arg away) or
# re-enabling ftrace (a real kernel rebuild) - see docs/design.md #4.
#
# Needs /dev/kvm, same as boot-time-test.sh - skips cleanly if absent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-boot.sh
source "$SCRIPT_DIR/lib-boot.sh"

OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../out}"
KERNEL="${KERNEL:-$OUT_DIR/vmlinux}"
ROOTFS="${ROOTFS:-$OUT_DIR/rootfs.ext4}"

if [ ! -e /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "SKIP: /dev/kvm not present/accessible in this environment." >&2
  exit 0
fi

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL - run kernel/build.sh first" >&2; exit 1; }
[ -f "$ROOTFS" ] || { echo "no rootfs at $ROOTFS - run rootfs/build-rootfs.sh first" >&2; exit 1; }

ensure_firecracker "$OUT_DIR"

run_dir="$(mktemp -d)"
trap 'rm -rf "$run_dir"' EXIT

sock="$run_dir/fc-profile.sock"
console_log="$run_dir/console-profile.log"

echo "warm-up boot (discarded - cold page cache for kernel/rootfs files)..." >&2
launch_and_configure "$sock" "$console_log"
start_instance "$sock"
wait_for_marker "$console_log" 'init: booting release' >/dev/null || { stop_instance; exit 1; }
stop_instance

launch_and_configure "$sock" "$console_log"

t0="$(date +%s%N)"
start_instance "$sock"

# Three checkpoints inside the same window boot-time-test.sh measures
# as one number:
#   t0 -> t_kernel:     Firecracker/KVM vCPU startup, before the guest
#                        has executed a single instruction of its own.
#   t_kernel -> t_init:  the kernel's own boot - decompression, driver
#                        probing, mounting the ext4 root - up to the
#                        moment it's about to exec /sbin/init.
#   t_init -> t1:        init's own setup (mount_pseudo_filesystems,
#                        attach_console) before it execs the release.
t_kernel="$(wait_for_marker "$console_log" 'Linux version')" || { stop_instance; exit 1; }
t_init="$(wait_for_marker "$console_log" 'Run /sbin/init as init process')" || { stop_instance; exit 1; }
t1="$(wait_for_marker "$console_log" 'init: booting release')" || { stop_instance; exit 1; }

stop_instance

fc_startup_ms=$(( (t_kernel - t0) / 1000000 ))
kernel_boot_ms=$(( (t_init - t_kernel) / 1000000 ))
init_setup_ms=$(( (t1 - t_init) / 1000000 ))
total_ms=$(( (t1 - t0) / 1000000 ))

echo "boot time breakdown (single run - see boot-time-test.sh for the statistical target check):"
printf '  %-58s %4d ms\n' "Firecracker/KVM startup (InstanceStart -> kernel entry)" "$fc_startup_ms"
printf '  %-58s %4d ms\n' "Kernel's own boot (kernel entry -> exec /sbin/init)" "$kernel_boot_ms"
printf '  %-58s %4d ms\n' "init's own setup (exec init -> booting release)" "$init_setup_ms"
printf '  %-58s %4d ms\n' "Total (InstanceStart -> booting release)" "$total_ms"

mkdir -p "$OUT_DIR"
cp "$console_log" "$OUT_DIR/last-profile-console.log"
echo "full console log: $OUT_DIR/last-profile-console.log"
