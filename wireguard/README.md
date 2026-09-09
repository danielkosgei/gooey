# wireguard (prototype)

Standalone shell scripts that bootstrap a data-plane node's WireGuard
identity and keep its mesh peers in sync with the control-plane node
registry. See
[`control-plane/docs/wireguard-mesh.md`](../control-plane/docs/wireguard-mesh.md)
for the full design, the verification that was actually run, and what's
deliberately deferred.

**This is a prototype, not a permanent home.** It exists because "Build
node agent for Firecracker microVM lifecycle management" (where this
logic should eventually live) hasn't been built yet. Keep the scripts
self-contained and dependency-light so folding them into the real agent
later is a port, not a rewrite.

## Files

- `bootstrap.sh` — generates a WireGuard keypair on the node if it
  doesn't have one yet. Never transmits or logs the private key; prints
  only the public key, which is what should get registered with the
  control plane.
- `reconcile.sh` — fetches this node's own mesh identity and every other
  active node's from the control-plane database, and applies the result
  as this node's WireGuard peer config via `wg syncconf` (atomic - adds
  new peers, removes stale ones, doesn't drop existing tunnels). Run this
  on a loop (cron/systemd timer/later the node agent's own scheduler),
  not just once.
- `self.sql` / `peers.sql` — the queries `reconcile.sh` uses. Talks to
  Postgres directly for now (no control-plane API or node agent exists
  yet to go through instead) - see the design doc for why the query
  *shape* here is what should carry over even once that changes.

## Running it

Needs `wg`/`wg-quick` (`wireguard-tools`), `ip` (`iproute2`), and `psql`
(`postgresql-client`) on the node, and `CAP_NET_ADMIN` to manage the
`wg0` interface.

```sh
export WG_KEY_DIR=/etc/wireguard          # optional, this is the default
./bootstrap.sh                             # generates a keypair, prints the public key

# Register the printed public key with the control plane (manual for now -
# see the design doc's §2/§5 on why), then:

export DATABASE_URL=postgres://...         # the control-plane database
export WG_SELF_NODE_ID=<this-node-id-in-the-registry>
./reconcile.sh                             # brings wg0 in sync with the registry
```
