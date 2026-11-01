#!/usr/bin/env bash
# What one observe-agent sample costs, by process count (docs/node-observability.md,
# "Overhead"). Needs erl/erlc (OTP 27+). Takes a minute: it builds nodes of up
# to 400k processes.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GUEST="$HERE/../priv/guest_agent"
WORK="$(mktemp -d)"

erlc -o "$WORK" "$GUEST/gooey_observe.erl" "$HERE/bench_observe.erl"
exec erl +P 2000000 -noshell -pa "$WORK" -eval 'bench_observe:main().'
