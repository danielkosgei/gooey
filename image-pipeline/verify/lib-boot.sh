#!/usr/bin/env bash
# Shared firecracker download/launch/wait helpers for boot-time-test.sh
# and profile-boot.sh. Not meant to be run directly - sourced with
# KERNEL/ROOTFS already set by the caller.

ensure_firecracker() {
  local out_dir="$1"
  FIRECRACKER_VERSION="1.17.0"
  FIRECRACKER_SHA256="06094a1108ae9e82aa4c23a775aa92758f53f1175d422270d9d6162cb9ade558"
  FIRECRACKER_BIN="$out_dir/firecracker-${FIRECRACKER_VERSION}"

  if [ ! -x "$FIRECRACKER_BIN" ]; then
    local tmp_tgz extract_dir
    tmp_tgz="$(mktemp)"
    curl -fsSL -o "$tmp_tgz" \
      "https://github.com/firecracker-microvm/firecracker/releases/download/v${FIRECRACKER_VERSION}/firecracker-v${FIRECRACKER_VERSION}-x86_64.tgz"
    echo "${FIRECRACKER_SHA256}  $tmp_tgz" | sha256sum -c -
    extract_dir="$(mktemp -d)"
    tar xzf "$tmp_tgz" -C "$extract_dir"
    find "$extract_dir" -name 'firecracker-v*-x86_64' -exec install -m 0755 {} "$FIRECRACKER_BIN" \;
    rm -rf "$tmp_tgz" "$extract_dir"
  fi
}

# Spawns firecracker against $sock (console piped to $console_log) and
# configures boot-source/drive/machine-config, blocking (with backoff -
# same readiness race node-agent's own client waits out, see
# node-agent/src/firecracker.rs's wait_until_ready) until its API
# socket is ready. Sets FC_PID. Deliberately doesn't call
# InstanceStart itself - callers issue that separately so they control
# exactly when the boot-time clock starts.
#
# $3 (boot_args) defaults to node-agent's real boot_args (see
# node-agent/src/vm_manager.rs's configure_and_start) - callers doing
# diagnostics-only boots (e.g. profile-initcalls.sh adding
# `initcall_debug`) can override it; that override is never what ships.
launch_and_configure() {
  local sock="$1" console_log="$2"
  local boot_args="${3:-console=ttyS0 reboot=k panic=1}"
  rm -f "$sock"

  "$FIRECRACKER_BIN" --api-sock "$sock" >"$console_log" 2>&1 &
  FC_PID=$!

  local waited_ms=0
  while [ ! -S "$sock" ]; do
    sleep 0.005
    waited_ms=$(( waited_ms + 5 ))
    if [ "$waited_ms" -gt 2000 ]; then
      echo "firecracker's API socket never appeared" >&2
      kill "$FC_PID" 2>/dev/null || true
      return 1
    fi
  done

  curl -s --unix-socket "$sock" -X PUT 'http://localhost/boot-source' \
    -H 'Content-Type: application/json' \
    -d "{\"kernel_image_path\":\"$KERNEL\",\"boot_args\":\"$boot_args\"}" \
    -o /dev/null
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/drives/rootfs' \
    -H 'Content-Type: application/json' \
    -d "{\"drive_id\":\"rootfs\",\"path_on_host\":\"$ROOTFS\",\"is_root_device\":true,\"is_read_only\":false}" \
    -o /dev/null
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/machine-config' \
    -H 'Content-Type: application/json' \
    -d '{"vcpu_count":1,"mem_size_mib":128}' \
    -o /dev/null
}

start_instance() {
  local sock="$1"
  curl -s --unix-socket "$sock" -X PUT 'http://localhost/actions' \
    -H 'Content-Type: application/json' \
    -d '{"action_type":"InstanceStart"}' \
    -o /dev/null
}

# Polls $console_log until $pattern (a plain grep pattern, not regex-
# escaped by this function - callers must keep patterns regex-safe)
# appears, up to $timeout_ms (default 5000). Prints the wall-clock
# time (date +%s%N) at which it first appeared, on success.
wait_for_marker() {
  local console_log="$1" pattern="$2" timeout_ms="${3:-5000}"
  local waited_ms=0
  while ! grep -q "$pattern" "$console_log" 2>/dev/null; do
    sleep 0.002
    waited_ms=$(( waited_ms + 2 ))
    if [ "$waited_ms" -gt "$timeout_ms" ]; then
      echo "marker '$pattern' never appeared within ${timeout_ms}ms - see $console_log" >&2
      return 1
    fi
  done
  date +%s%N
}

stop_instance() {
  kill "$FC_PID" 2>/dev/null || true
  wait "$FC_PID" 2>/dev/null || true
}
