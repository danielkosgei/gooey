#!/usr/bin/env bash
# Real, bare-metal verification that hot upgrades keep live connections:
# boots the WebSocket fixture app (control-plane/test-fixtures/ws_app) in
# a real Firecracker VM through the real node-agent binary, holds
# CONNECTIONS real WebSocket connections open from the host
# (examples/ws_load.rs), applies every upgrade in FIXTURES_DIR/plan.txt
# through node-agent's own POST /vms/:id/hot-upgrade - the exact path
# control-plane drives in production - and fails unless every step ends
# as planned and no connection dropped or lost its server-side state.
#
# Inputs:
#   IMAGES_DIR    vmlinux + erts-drive.ext4 (image-pipeline's artifacts)
#   FIXTURES_DIR  rootfs.ext4 carrying the fixture release, packages/,
#                 plan.txt - built by node-agent-bare-metal.yml's
#                 hot-upgrade-fixtures job (control-plane's
#                 hot_upgrade_bare_metal_fixtures + swap-release.sh)
#
# Needs /dev/kvm (unlike verify-real-boot.sh it fails without it: this
# script only exists to run on the kvm runner), a built node-agent binary
# with cap_net_admin, and the ws_load example.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_DIR="${IMAGES_DIR:-$SCRIPT_DIR/test-images}"
FIXTURES_DIR="${FIXTURES_DIR:-$SCRIPT_DIR/hot-upgrade-fixtures/ws}"
NODE_AGENT_BIN="${NODE_AGENT_BIN:-$SCRIPT_DIR/target/release/node-agent}"
WS_LOAD_BIN="${WS_LOAD_BIN:-$SCRIPT_DIR/target/release/examples/ws_load}"
PORT="${PORT:-17778}"
CONNECTIONS="${CONNECTIONS:-500}"
WS_PORT=8080
NODE_ID="hot-upgrade-verify"
VM_ID="hotup-$$"

[ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "FAIL: /dev/kvm not accessible - this check only runs on the kvm runner" >&2; exit 1; }
[ -x "$NODE_AGENT_BIN" ] || { echo "no node-agent binary at $NODE_AGENT_BIN" >&2; exit 1; }
[ -x "$WS_LOAD_BIN" ] || { echo "no ws_load binary at $WS_LOAD_BIN - cargo build --release --example ws_load" >&2; exit 1; }
for f in "$IMAGES_DIR/vmlinux" "$IMAGES_DIR/erts-drive.ext4" "$FIXTURES_DIR/rootfs.ext4" "$FIXTURES_DIR/plan.txt"; do
  [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }
done

RUNTIME_DIR="$(mktemp -d)"
AGENT_LOG="$RUNTIME_DIR/node-agent.log"
CONSOLE_LOG="$RUNTIME_DIR/$VM_ID.console.log"
STOP_FILE="$RUNTIME_DIR/stop"
REPORT="$RUNTIME_DIR/report"

cleanup() {
  touch "$STOP_FILE"
  [ -n "${LOAD_PID:-}" ] && { kill "$LOAD_PID" 2>/dev/null || true; wait "$LOAD_PID" 2>/dev/null || true; }
  curl -s -X DELETE "http://127.0.0.1:$PORT/vms/$VM_ID" >/dev/null 2>&1 || true
  [ -n "${AGENT_PID:-}" ] && { kill "$AGENT_PID" 2>/dev/null || true; wait "$AGENT_PID" 2>/dev/null || true; }
  rm -rf "$RUNTIME_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- node-agent log ---" >&2; cat "$AGENT_LOG" >&2 2>/dev/null || true
  echo "--- VM console log ---" >&2; cat "$CONSOLE_LOG" >&2 2>/dev/null || true
  echo "--- host network towards $GUEST_IP ---" >&2
  { ip -br addr; ip route get "$GUEST_IP"; ping -c 2 -W 1 "$GUEST_IP"; } >&2 2>&1 || true
  [ -f "$REPORT.ready" ] && { echo "--- load client (at ready) ---" >&2; cat "$REPORT.ready" >&2; }
  exit 1
}

# node-agent's network::tap_addresses: a pure function of the byte sums
# of node id and vm id.
byte_sum() { printf '%s' "$1" | od -An -v -tu1 | awk '{ for (i = 1; i <= NF; i++) s += $i } END { print s + 0 }'; }
node_slot=$(( 1 + $(byte_sum "$NODE_ID") % 255 ))
vm_slot=$(( $(byte_sum "$VM_ID") % 64 ))
GUEST_IP="172.16.$node_slot.$(( vm_slot * 4 + 2 ))"

sha() { sha256sum "$1" | cut -d' ' -f1; }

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
body="{\"vm_id\":\"$VM_ID\",\"kernel_source\":\"file://$IMAGES_DIR/vmlinux\",\"kernel_sha256\":\"$(sha "$IMAGES_DIR/vmlinux")\",\"rootfs_source\":\"file://$FIXTURES_DIR/rootfs.ext4\",\"rootfs_sha256\":\"$(sha "$FIXTURES_DIR/rootfs.ext4")\",\"erts_source\":\"file://$IMAGES_DIR/erts-drive.ext4\",\"erts_sha256\":\"$(sha "$IMAGES_DIR/erts-drive.ext4")\",\"vcpu_count\":1,\"mem_size_mib\":256}"
code="$(curl -s -o "$RUNTIME_DIR/start.json" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/vms" -d "$body")"
[ "$code" = "201" ] || fail "POST /vms returned $code: $(cat "$RUNTIME_DIR/start.json")"

echo "waiting for the fixture app to listen on $GUEST_IP:$WS_PORT..."
up=0
for _ in $(seq 1 120); do
  if timeout 1 bash -c "exec 3<>/dev/tcp/$GUEST_IP/$WS_PORT" 2>/dev/null; then up=1; break; fi
  case "$(curl -s "http://127.0.0.1:$PORT/vms/$VM_ID")" in
    *'"status":"running"'* | *'"status":"starting"'*) ;;
    *) fail "VM left running state: $(curl -s "http://127.0.0.1:$PORT/vms/$VM_ID")" ;;
  esac
  sleep 0.5
done
[ "$up" = 1 ] || fail "fixture app never listened on $GUEST_IP:$WS_PORT"

echo "opening $CONNECTIONS WebSocket connections..."
"$WS_LOAD_BIN" "$GUEST_IP:$WS_PORT" "$CONNECTIONS" "$STOP_FILE" "$REPORT" 200 &
LOAD_PID=$!
for _ in $(seq 1 1300); do [ -f "$REPORT.ready" ] && break; sleep 0.1; done
[ -f "$REPORT.ready" ] || fail "load client never reported ready"
connected="$(sed -n 's/^connected=//p' "$REPORT.ready")"
[ "$connected" = "$CONNECTIONS" ] || fail "only $connected of $CONNECTIONS connections came up"
echo "all $CONNECTIONS connected; letting traffic flow..."
sleep 3

expected_tags="v1"
while read -r cur new expect tag; do
  [ -n "$cur" ] || continue
  pkg="$FIXTURES_DIR/packages/$new.tar.gz"
  echo
  echo "=== hot upgrade $cur -> $new (expect $expect)"
  req="{\"release_name\":\"wsapp\",\"current_vsn\":\"$cur\",\"new_vsn\":\"$new\",\"package_source\":\"file://$pkg\",\"package_sha256\":\"$(sha "$pkg")\"}"
  # node-agent relays in the background: start it, then poll for the verdict.
  code="$(curl -s -o "$RUNTIME_DIR/upgrade.json" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/vms/$VM_ID/hot-upgrade" -d "$req")"
  [ "$code" = "202" ] || fail "POST hot-upgrade returned $code: $(cat "$RUNTIME_DIR/upgrade.json")"
  for _ in $(seq 1 360); do
    resp="$(curl -s --max-time 10 "http://127.0.0.1:$PORT/vms/$VM_ID/hot-upgrade")"
    case "$resp" in *'"status":"in_progress"'*) sleep 0.5 ;; *) break ;; esac
  done
  # One event per line for the log.
  echo "$resp" | sed 's/","/"\n  "/g; s/"events":\["/events:\n  "/'
  status="$(printf '%s' "$resp" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')"
  [ "$status" = "$expect" ] || fail "$cur -> $new ended '$status', expected '$expect'"
  case ",$expected_tags," in *",$tag,"*) ;; *) expected_tags="$expected_tags,$tag" ;; esac
  # Traffic on the new (or restored) code before the next step.
  sleep 3
done < "$FIXTURES_DIR/plan.txt"

echo
echo "stopping load client..."
touch "$STOP_FILE"
wait "$LOAD_PID" || true
LOAD_PID=""
[ -f "$REPORT" ] || fail "load client wrote no report"
cat "$REPORT"

value() { sed -n "s/^$1=//p" "$REPORT"; }
[ "$(value connected)" = "$CONNECTIONS" ] || fail "connected=$(value connected), expected $CONNECTIONS"
[ "$(value disconnects)" = "0" ] || fail "$(value disconnects) connection(s) dropped: $(value reasons)"
[ "$(value gaps)" = "0" ] || fail "$(value gaps) counter gap(s) - connection state lost: $(value reasons)"
[ "$(value tags)" = "$expected_tags" ] || fail "code versions seen: $(value tags), expected $expected_tags"

echo
echo "OK: $CONNECTIONS connections held through every hot upgrade in plan.txt on a real VM - $(value messages) messages, 0 disconnects, 0 gaps"
