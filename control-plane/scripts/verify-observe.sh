#!/usr/bin/env bash
# Ground-truth check for the guest observe agent (docs/node-observability.md,
# "Verification"): runs the sampler on a node with known contents and compares
# its numbers with recon and observer_backend on the same node.
#
# Needs: erl/erlc (OTP 27+, for `json`), curl, sha256sum, and network access to
# repo.hex.pm for recon (fetched once into $WORK, checked against a pinned
# sha256, compiled with erlc - nothing is added to the project).
#
#   scripts/verify-observe.sh            # exit 0 if every comparison holds
#   WORK=/some/dir scripts/verify-observe.sh   # keep the downloads between runs
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GUEST="$HERE/../priv/guest_agent"
WORK="${WORK:-$(mktemp -d)}"

RECON_VERSION=2.5.6
RECON_SHA256=96c6799792d735cc0f0fd0f86267e9d351e63339cbe03df9d162010cefc26bb0

mkdir -p "$WORK/recon-src" "$WORK/ebin"

if [ ! -f "$WORK/ebin/recon.beam" ]; then
  curl -sfL "https://repo.hex.pm/tarballs/recon-$RECON_VERSION.tar" -o "$WORK/recon.tar"
  echo "$RECON_SHA256  $WORK/recon.tar" | sha256sum -c - >/dev/null \
    || { echo "recon tarball does not match the pinned checksum" >&2; exit 2; }
  tar -xf "$WORK/recon.tar" -C "$WORK/recon-src"
  tar -xzf "$WORK/recon-src/contents.tar.gz" -C "$WORK/recon-src"
  erlc -o "$WORK/ebin" "$WORK"/recon-src/src/*.erl
fi

erlc -o "$WORK/ebin" "$GUEST/gooey_observe.erl" "$GUEST/gooey_observe_agent.erl" \
  "$HERE/verify_observe.erl"

echo "node: $(erl -noshell -eval 'io:format("OTP ~s, ~B schedulers", [erlang:system_info(otp_release), erlang:system_info(schedulers_online)]), halt().')"
exec erl -noshell -pa "$WORK/ebin" -eval 'verify_observe:main().'
