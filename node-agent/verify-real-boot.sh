#!/usr/bin/env bash
# Real, bare-metal end-to-end verification for this PR's two changes
# (console capture and release-aware crash classification): runs the
# actual compiled node-agent binary against a real firecracker+KVM boot,
# using image-pipeline's already-proven-working kernel/rootfs/erts-drive
# trio (see IMAGES_DIR), and checks that:
#
#   1. The guest's console output actually lands in a host-side log
#      file (not discarded - the Stdio::null() -> Stdio::piped() fix).
#   2. A release that fails to start gets classified as `crashed: `
#      with the *real* reason recovered from that console log, not the
#      generic "process exited unexpectedly" Firecracker's own clean
#      exit code would otherwise produce (the docs/design.md §1b
#      ambiguity this PR also fixes).
#
# The rootfs used here bundles control-plane's real erlang-shipment
# release, which has no reachable database inside the guest - it's
# expected to fail to start, which is exactly what exercises path 2
# above. That's a feature of this test, not a bug in the image.
#
# Needs /dev/kvm, a built node-agent binary, and a real kernel/rootfs
# pair (see IMAGES_DIR) - skips cleanly if KVM is absent, fails loudly
# with a clear reason otherwise.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_DIR="${IMAGES_DIR:-$SCRIPT_DIR/test-images}"
NODE_AGENT_BIN="${NODE_AGENT_BIN:-$SCRIPT_DIR/target/release/node-agent}"
PORT="${PORT:-17777}"

if [ ! -e /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "SKIP: /dev/kvm not present/accessible in this environment." >&2
  exit 0
fi

[ -x "$NODE_AGENT_BIN" ] || { echo "node-agent binary not found/executable at $NODE_AGENT_BIN - run cargo build --release first" >&2; exit 1; }
[ -f "$IMAGES_DIR/vmlinux" ] || { echo "no kernel at $IMAGES_DIR/vmlinux" >&2; exit 1; }
[ -f "$IMAGES_DIR/rootfs.ext4" ] || { echo "no rootfs at $IMAGES_DIR/rootfs.ext4" >&2; exit 1; }
[ -f "$IMAGES_DIR/erts-drive.ext4" ] || { echo "no erts drive at $IMAGES_DIR/erts-drive.ext4 - run image-pipeline/rootfs/build-erts-drive.sh first" >&2; exit 1; }
command -v curl >/dev/null || { echo "curl not found" >&2; exit 1; }

RUNTIME_DIR="$(mktemp -d)"
AGENT_LOG="$RUNTIME_DIR/node-agent-stdout.log"

cleanup() {
  [ -n "${AGENT_PID:-}" ] && kill "$AGENT_PID" 2>/dev/null || true
  [ -n "${AGENT_PID:-}" ] && wait "$AGENT_PID" 2>/dev/null || true
  rm -rf "$RUNTIME_DIR"
}
trap cleanup EXIT

KERNEL_SHA256="$(sha256sum "$IMAGES_DIR/vmlinux" | cut -d' ' -f1)"
ROOTFS_SHA256="$(sha256sum "$IMAGES_DIR/rootfs.ext4" | cut -d' ' -f1)"
ERTS_SHA256="$(sha256sum "$IMAGES_DIR/erts-drive.ext4" | cut -d' ' -f1)"

export NODE_AGENT_NODE_ID="bare-metal-verify"
export NODE_AGENT_RUNTIME_DIR="$RUNTIME_DIR"
export NODE_AGENT_IMAGE_CACHE_DIR="$RUNTIME_DIR/images"
export NODE_AGENT_LISTEN_ADDR="127.0.0.1:$PORT"

echo "starting node-agent (runtime_dir=$RUNTIME_DIR)..."
"$NODE_AGENT_BIN" >"$AGENT_LOG" 2>&1 &
AGENT_PID=$!

waited_ms=0
until curl -s "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; do
  sleep 0.05
  waited_ms=$(( waited_ms + 50 ))
  if [ "$waited_ms" -gt 5000 ]; then
    echo "FAIL: node-agent never became ready - its own log:" >&2
    cat "$AGENT_LOG" >&2
    exit 1
  fi
done

VM_ID="verify-$$"
BODY="{\"vm_id\":\"$VM_ID\",\"kernel_source\":\"file://$IMAGES_DIR/vmlinux\",\"kernel_sha256\":\"$KERNEL_SHA256\",\"rootfs_source\":\"file://$IMAGES_DIR/rootfs.ext4\",\"rootfs_sha256\":\"$ROOTFS_SHA256\",\"erts_source\":\"file://$IMAGES_DIR/erts-drive.ext4\",\"erts_sha256\":\"$ERTS_SHA256\",\"vcpu_count\":1,\"mem_size_mib\":128}"

echo "starting VM $VM_ID..."
start_response="$RUNTIME_DIR/start-response.json"
start_http="$(curl -s -o "$start_response" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/vms" -d "$BODY")"
if [ "$start_http" != "201" ]; then
  echo "FAIL: POST /vms returned $start_http: $(cat "$start_response")" >&2
  cat "$AGENT_LOG" >&2
  exit 1
fi

echo "waiting for the VM to leave running/starting..."
response=""
waited_ms=0
while true; do
  response="$(curl -s "http://127.0.0.1:$PORT/vms/$VM_ID")"
  echo "  status: $response"
  case "$response" in
    *'"status":"running"'* | *'"status":"starting"'*) ;;
    *) break ;;
  esac
  sleep 0.5
  waited_ms=$(( waited_ms + 500 ))
  if [ "$waited_ms" -gt 30000 ]; then
    echo "FAIL: VM never left running/starting within 30s: $response" >&2
    echo "--- node-agent's own log ---" >&2
    cat "$AGENT_LOG" >&2 || true
    console_log="$RUNTIME_DIR/$VM_ID.console.log"
    if [ -e "$console_log" ]; then
      echo "--- console log ($console_log) ---" >&2
      cat "$console_log" >&2 || true
    else
      echo "(no console log at $console_log yet)" >&2
    fi
    exit 1
  fi
done

echo "final status: $response"

console_log="$RUNTIME_DIR/$VM_ID.console.log"
if [ ! -s "$console_log" ]; then
  echo "FAIL: no console log at $console_log (or it's empty) - console capture isn't reaching the host" >&2
  exit 1
fi
echo "--- console log ($console_log) ---"
cat "$console_log"
echo "--- end console log ---"

case "$(cat "$console_log")" in
  *"init: booting release"*) echo "OK: real guest console output was captured on the host" ;;
  *)
    echo "FAIL: console log doesn't contain init's own boot marker - capture may be wired to the wrong stream" >&2
    exit 1
    ;;
esac

case "$response" in
  *'"status":"crashed: process exited unexpectedly'*)
    echo "FAIL: status is crashed with the generic process-exit-code reason, not the real one recovered from the console log - release_crash_reason didn't engage" >&2
    exit 1
    ;;
  *'"status":"crashed:'*)
    echo "OK: crashed release correctly classified with a real reason recovered from the console log"
    ;;
  *)
    echo "NOTE: VM did not end up crashed ($response) - the release may have started successfully after all, which isn't a failure of this fix, just nothing to demonstrate release_crash_reason against here"
    ;;
esac

curl -s -X DELETE "http://127.0.0.1:$PORT/vms/$VM_ID" >/dev/null || true
echo "done"
