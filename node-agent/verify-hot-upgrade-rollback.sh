#!/usr/bin/env bash
# Real, bare-metal verification of automatic rollback on a failed hot
# upgrade: boots the fault-injection fixture (control-plane/test-fixtures/
# rollback_app, v1) in a real Firecracker VM through the real node-agent,
# then applies each fault-injected v2 in FIXTURES_DIR/plan.txt through
# node-agent's own hot-upgrade API and checks the node comes back healthy
# on v1 every time:
#
#   unhealthy, crash loop, hang   rolled back in place, counter intact
#   crash in code_change          OTP restarts the node in place, on v1
#   halt                          the VM stops; restarted, it boots v1
#   healthy v2                    committed
#
# After each step: the node's code and state version (v1/1), its health
# check, the app running, the counter (kept, or reset where the node
# restarted), and the guest's own view of the permanent release.
#
# Inputs as verify-hot-upgrade.sh: IMAGES_DIR (vmlinux, erts-drive.ext4)
# and FIXTURES_DIR (rootfs.ext4, packages/, plan.txt - built by
# node-agent-bare-metal.yml from control-plane's
# hot_upgrade_rollback_bare_metal_fixtures). Needs /dev/kvm.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_DIR="${IMAGES_DIR:-$SCRIPT_DIR/test-images}"
FIXTURES_DIR="${FIXTURES_DIR:-$SCRIPT_DIR/hot-upgrade-fixtures/rollback}"
NODE_AGENT_BIN="${NODE_AGENT_BIN:-$SCRIPT_DIR/target/release/node-agent}"
PORT="${PORT:-17779}"
CTL_PORT=8081
NODE_ID="hot-rollback-verify"
VM_ID="rollback-$$"
# Upgrade request to verdict, per step (5s soak window, 1-vCPU guest).
RECOVERY_BOUND_S=60

[ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "FAIL: /dev/kvm not accessible - this check only runs on the kvm runner" >&2; exit 1; }
[ -x "$NODE_AGENT_BIN" ] || { echo "no node-agent binary at $NODE_AGENT_BIN" >&2; exit 1; }
for f in "$IMAGES_DIR/vmlinux" "$IMAGES_DIR/erts-drive.ext4" "$FIXTURES_DIR/rootfs.ext4" "$FIXTURES_DIR/plan.txt"; do
  [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }
done

RUNTIME_DIR="$(mktemp -d)"
AGENT_LOG="$RUNTIME_DIR/node-agent.log"
CONSOLE_LOG="$RUNTIME_DIR/$VM_ID.console.log"

cleanup() {
  curl -s -X DELETE "http://127.0.0.1:$PORT/vms/$VM_ID?force=true" >/dev/null 2>&1 || true
  [ -n "${AGENT_PID:-}" ] && { kill "$AGENT_PID" 2>/dev/null || true; wait "$AGENT_PID" 2>/dev/null || true; }
  rm -rf "$RUNTIME_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- node-agent log ---" >&2; cat "$AGENT_LOG" >&2 2>/dev/null || true
  echo "--- VM console log (tail) ---" >&2; tail -n 120 "$CONSOLE_LOG" >&2 2>/dev/null || true
  exit 1
}

byte_sum() { printf '%s' "$1" | od -An -v -tu1 | awk '{ for (i = 1; i <= NF; i++) s += $i } END { print s + 0 }'; }
node_slot=$(( 1 + $(byte_sum "$NODE_ID") % 255 ))
vm_slot=$(( $(byte_sum "$VM_ID") % 64 ))
GUEST_IP="172.16.$node_slot.$(( vm_slot * 4 + 2 ))"

sha() { sha256sum "$1" | cut -d' ' -f1; }
api() { curl -s --max-time 30 -X "$1" "http://127.0.0.1:$PORT$2" ${3:+-d "$3"}; }
field() { sed -n "s/.*\"$1\":\"\\{0,1\\}\\([^\",}]*\\).*/\\1/p"; }

# One line to the fixture's control port (rbapp_ctl).
ctl() {
  local reply
  exec 3<>"/dev/tcp/$GUEST_IP/$CTL_PORT" || return 1
  printf '%s\n' "$1" >&3
  read -r -t 5 reply <&3 || true
  exec 3>&-
  printf '%s' "$reply" | tr -d '\r'
}

wait_ctl() {
  for _ in $(seq 1 240); do
    [ "$(ctl APP 2>/dev/null)" = "running" ] && return 0
    sleep 0.5
  done
  fail "the fixture never answered on $GUEST_IP:$CTL_PORT"
}

VM_BODY="{\"vm_id\":\"$VM_ID\",\"kernel_source\":\"file://$IMAGES_DIR/vmlinux\",\"kernel_sha256\":\"$(sha "$IMAGES_DIR/vmlinux")\",\"rootfs_source\":\"file://$FIXTURES_DIR/rootfs.ext4\",\"rootfs_sha256\":\"$(sha "$FIXTURES_DIR/rootfs.ext4")\",\"erts_source\":\"file://$IMAGES_DIR/erts-drive.ext4\",\"erts_sha256\":\"$(sha "$IMAGES_DIR/erts-drive.ext4")\",\"vcpu_count\":1,\"mem_size_mib\":256}"

start_vm() {
  local code
  code="$(curl -s -o "$RUNTIME_DIR/start.json" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/vms" -d "$VM_BODY")"
  [ "$code" = "201" ] || fail "POST /vms returned $code: $(cat "$RUNTIME_DIR/start.json")"
  wait_ctl
}

export NODE_AGENT_NODE_ID="$NODE_ID"
export NODE_AGENT_RUNTIME_DIR="$RUNTIME_DIR"
export NODE_AGENT_IMAGE_CACHE_DIR="$RUNTIME_DIR/images"
export NODE_AGENT_LISTEN_ADDR="127.0.0.1:$PORT"

echo "starting node-agent..."
"$NODE_AGENT_BIN" >"$AGENT_LOG" 2>&1 &
AGENT_PID=$!
for _ in $(seq 1 100); do curl -s "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break; sleep 0.05; done
curl -s "http://127.0.0.1:$PORT/healthz" >/dev/null || fail "node-agent never became ready"

echo "starting VM $VM_ID (guest ip $GUEST_IP)..."
start_vm
echo "fixture up: $(ctl VSN)"

failures=0
check() {
  if [ "$2" = "$3" ]; then echo "  ok    $1: $2"; else echo "  FAIL  $1: got '$2', want '$3'"; failures=$((failures + 1)); fi
}

count=0
while read -r cur new expect after; do
  [ -n "$cur" ] || continue
  for _ in 1 2 3; do ctl BUMP >/dev/null; count=$((count + 1)); done
  pkg="$FIXTURES_DIR/packages/$new.tar.gz"
  echo
  echo "=== $cur -> $new: expect $expect, then $after"
  started=$(date +%s)
  code="$(curl -s -o "$RUNTIME_DIR/upgrade.json" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/vms/$VM_ID/hot-upgrade" \
    -d "{\"release_name\":\"rbapp\",\"current_vsn\":\"$cur\",\"new_vsn\":\"$new\",\"package_source\":\"file://$pkg\",\"package_sha256\":\"$(sha "$pkg")\"}")"
  [ "$code" = "202" ] || fail "POST hot-upgrade returned $code: $(cat "$RUNTIME_DIR/upgrade.json")"
  status=in_progress
  while [ "$status" = "in_progress" ]; do
    [ $(( $(date +%s) - started )) -le "$RECOVERY_BOUND_S" ] || fail "no verdict within ${RECOVERY_BOUND_S}s"
    sleep 0.5
    progress="$(api GET "/vms/$VM_ID/hot-upgrade")"
    status="$(printf '%s' "$progress" | field status)"
  done
  took=$(( $(date +%s) - started ))
  printf '%s\n' "$progress" | sed 's/","/"\n    "/g; s/"events":\["/events:\n    "/' | cut -c1-200
  check "outcome (${took}s)" "$status" "$expect"

  case "$after" in
    reset)
      # OTP restarted the node in place: wait for the app to come back.
      sleep 2; wait_ctl; count=0 ;;
    restart)
      echo "  waiting for the VM to stop..."
      for _ in $(seq 1 60); do
        case "$(api GET "/vms/$VM_ID")" in *'"status":"stopped"'* | *'"status":"crashed'*) break ;; esac
        sleep 0.5
      done
      echo "  VM: $(api GET "/vms/$VM_ID")"
      echo "  restarting it (same id, same image)..."
      start_vm; count=0 ;;
  esac

  case "$after" in
    upgraded) check "code/state" "$(ctl VSN)" "v2/2"; want_permanent="$new" ;;
    *) check "code/state" "$(ctl VSN)" "v1/1"; want_permanent="$cur" ;;
  esac
  check health "$(ctl HEALTH)" ok
  check app "$(ctl APP)" running
  check counter "$(ctl GET)" "$count"
  release="$(api GET "/vms/$VM_ID/release-status")"
  echo "  guest: $release"
  case "$after" in
    # A fresh boot hasn't bootstrapped release_handler: there's no
    # release record yet, only the release it booted.
    restart) ;;
    *) check "permanent release" "$(printf '%s' "$release" | field permanent)" "$want_permanent" ;;
  esac
done < "$FIXTURES_DIR/plan.txt"

echo
[ "$failures" = 0 ] || fail "$failures check(s) failed"
echo "OK: every fault-injected upgrade left the node healthy on v1, and the healthy one was committed - on a real VM"
