#!/usr/bin/env bash
# Starts Pebble (Let's Encrypt's test CA) and pebble-challtestsrv (its
# test DNS server) in the background, for the certificate tests in
# test/control_plane/certs/ - see docs/edge-tls.md §Testing. Linux only:
# Pebble must reach the edge the test starts on 127.0.0.1:5002 (Pebble's
# HTTP-01 port), and resolves every test name to 127.0.0.1 through
# challtestsrv's DNS on :8053.
#
# Run from control-plane/. Needs Go (to install the two binaries once,
# into $GOBIN or ~/go/bin). Logs go to $PEBBLE_LOG_DIR (/tmp/pebble).
# Stop them with `pkill -f pebble`.
set -euo pipefail

PEBBLE_VERSION=v2.10.1
bin="${GOBIN:-$HOME/go/bin}"
logs="${PEBBLE_LOG_DIR:-/tmp/pebble}"
mkdir -p "$logs"

for tool in pebble pebble-challtestsrv; do
  if [ ! -x "$bin/$tool" ]; then
    GOBIN="$bin" go install "github.com/letsencrypt/pebble/v2/cmd/$tool@$PEBBLE_VERSION"
  fi
done

# Only DNS and the management API: challtestsrv's own HTTP-01 server would
# take :5002, which the edge under test needs.
"$bin/pebble-challtestsrv" -defaultIPv4 127.0.0.1 -defaultIPv6 "" \
  -dnsserver :8053 -management :8055 \
  -http01 "" -https01 "" -doh "" -tlsalpn01 "" >"$logs/challtestsrv.log" 2>&1 &

# NOSLEEP: validate at once rather than after a random delay. Pebble's
# default 5% of nonces rejected stays on - the client's badNonce retry is
# part of what's being tested.
PEBBLE_VA_NOSLEEP=1 "$bin/pebble" -config test/pebble/pebble-config.json \
  -dnsserver 127.0.0.1:8053 >"$logs/pebble.log" 2>&1 &

for _ in $(seq 1 30); do
  if curl -sk https://localhost:14000/dir >/dev/null && curl -s http://localhost:8055 >/dev/null; then
    echo "pebble ready: https://localhost:14000/dir"
    exit 0
  fi
  sleep 1
done
echo "pebble did not come up; logs in $logs" >&2
cat "$logs"/*.log >&2
exit 1
