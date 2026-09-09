#!/usr/bin/env bash
# Generates this node's WireGuard keypair if it doesn't already have one.
#
# The private key never leaves this machine and is never transmitted or
# logged - only the public key gets registered with the control plane
# (see ../docs/wireguard-mesh.md). This is a standalone prototype; it's
# meant to be folded into the node agent once "Build node agent for
# Firecracker microVM lifecycle management" exists, not to stay a
# separate script forever.
set -euo pipefail

: "${WG_KEY_DIR:=/etc/wireguard}"
private_key_file="$WG_KEY_DIR/privatekey"
public_key_file="$WG_KEY_DIR/publickey"

mkdir -p "$WG_KEY_DIR"
chmod 700 "$WG_KEY_DIR"

if [ ! -f "$private_key_file" ]; then
  umask 077
  wg genkey > "$private_key_file"
  wg pubkey < "$private_key_file" > "$public_key_file"
  echo "wireguard/bootstrap.sh: generated a new keypair in $WG_KEY_DIR" >&2
else
  echo "wireguard/bootstrap.sh: keypair already exists in $WG_KEY_DIR, leaving it alone" >&2
fi

echo "Public key (register this with the control plane - never the private key):" >&2
cat "$public_key_file"
