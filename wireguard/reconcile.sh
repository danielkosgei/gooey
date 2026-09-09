#!/usr/bin/env bash
# Reconciles this node's WireGuard interface against the control-plane
# node registry: fetches every other active node's mesh identity, builds
# a fresh peer config, and applies it with `wg syncconf` - atomic, so
# peers that are still present keep their tunnel instead of it being
# torn down and rebuilt, while stale peers (decommissioned/removed since
# the last run) are dropped and newly-registered ones are added.
#
# Run this on a loop/timer (cron, a systemd timer, or later the node
# agent's own job scheduler) - it's idempotent, safe to run repeatedly.
#
# Prototype: talks to Postgres directly via psql rather than through a
# real control-plane API or the node agent, since neither exists yet
# (see ../docs/wireguard-mesh.md). Meant to be folded into the node agent
# once "Build node agent for Firecracker microVM lifecycle management"
# exists - the query shape in peers.sql/self.sql is what should carry
# over, even once *how* it's fetched changes.
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must be set (the control-plane database)}"
: "${WG_INTERFACE:=wg0}"
: "${WG_SELF_NODE_ID:?WG_SELF_NODE_ID must be set (the registry id of this node)}"
: "${WG_PRIVATE_KEY_FILE:=/etc/wireguard/privatekey}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

self_row=$(psql "$DATABASE_URL" -At -F $'\t' -v self_id="$WG_SELF_NODE_ID" -f "$script_dir/self.sql")
if [ -z "$self_row" ]; then
  echo "wireguard/reconcile.sh: node $WG_SELF_NODE_ID not found (or decommissioned) in the registry" >&2
  exit 1
fi
IFS=$'\t' read -r self_mesh_ip self_wg_port <<<"$self_row"

# Idempotent: safe to run every time, not just at first boot.
ip link show "$WG_INTERFACE" >/dev/null 2>&1 || ip link add "$WG_INTERFACE" type wireguard
ip address show dev "$WG_INTERFACE" | grep -q " ${self_mesh_ip}/16 " \
  || ip address add "${self_mesh_ip}/16" dev "$WG_INTERFACE"
ip link set "$WG_INTERFACE" up

peers_tsv=$(psql "$DATABASE_URL" -At -F $'\t' -v self_id="$WG_SELF_NODE_ID" -f "$script_dir/peers.sql")

tmp_conf=$(mktemp)
trap 'rm -f "$tmp_conf"' EXIT

{
  echo "[Interface]"
  echo "PrivateKey = $(cat "$WG_PRIVATE_KEY_FILE")"
  echo "ListenPort = $self_wg_port"
  echo
  if [ -n "$peers_tsv" ]; then
    while IFS=$'\t' read -r hostname public_key mesh_ip wg_listen_port; do
      [ -z "${hostname:-}" ] && continue
      echo "[Peer]"
      echo "PublicKey = $public_key"
      echo "AllowedIPs = ${mesh_ip}/32"
      echo "Endpoint = ${hostname}:${wg_listen_port}"
      # Nodes are often behind NAT (cross-region cloud VMs); without this
      # the tunnel goes idle and silently drops.
      echo "PersistentKeepalive = 25"
      echo
    done <<<"$peers_tsv"
  fi
} >"$tmp_conf"

wg syncconf "$WG_INTERFACE" "$tmp_conf"

peer_count=$(grep -c '^\[Peer\]' "$tmp_conf" || true)
echo "wireguard/reconcile.sh: synced $peer_count peer(s) on $WG_INTERFACE" >&2
