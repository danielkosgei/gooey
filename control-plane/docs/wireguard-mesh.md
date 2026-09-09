# WireGuard mesh for data-plane nodes

Status: **implemented and verified** (with two Docker containers standing
in for "two nodes in different regions" - see §5). Scope is deliberately
network-layer only: two nodes reaching each other over an encrypted
tunnel. Distributed Erlang running on top of this is a separate,
already-done task (`docs/clustering.md`) - it isn't reconfigured to
actually use the mesh yet, since that wiring is explicitly out of scope
here.

## 1. Topology: full mesh

Every node peers with every other node directly, matching "mesh" in the
task title. This is `O(N^2)` peer configs and doesn't scale indefinitely -
fine at today's node counts, but a fleet of hundreds+ nodes would want
regional hub relays instead. Not solved here; flagging it is the
deliverable at this stage, per the task brief's own instruction not to
build for scale prematurely.

## 2. Keypairs: generated locally, private key never leaves the node

`wireguard/bootstrap.sh` runs `wg genkey`/`wg pubkey` on the node itself,
writes the private key to `/etc/wireguard/privatekey` (mode 600, `umask
077`), and prints only the public key. The private key is never
transmitted, logged, or written anywhere the control plane can read - the
registry only ever stores `mesh_public_key`.

**Not in scope here**: getting that public key from `bootstrap.sh`'s
stdout into the `nodes` table is a real registration flow that depends on
the node agent (still Backlog) or a control-plane API endpoint (also
still a placeholder). This task registers nodes by inserting rows
directly - see §5 - as the node agent's stand-in until it exists.

## 3. Registry / data model changes

Extended, not replaced, the existing `nodes`/`regions` tables from
`docs/data-model.md` - `mesh_public_key` and `mesh_ip` already existed
(anticipated exactly for this by the clustering task's own gotchas), so
this task only needed to add:

- `regions.region_index` (migration `20260909131635-...`, `generated
  always as identity`) - a small, stable per-region number the overlay
  CIDR partitions on. A region's UUID isn't a compact address-space slot;
  this is.
- `nodes.wg_listen_port` (same migration, `int not null default 51820`).

`mesh_ip` now has concrete meaning: the node's WireGuard overlay address,
assigned by `control_plane/wireguard.overlay_ip` - see §4. `nodes.create`
computes it itself rather than taking it as a parameter (see
`control_plane/persistence/nodes.gleam`), which is also why a node's
`id` is now generated client-side (`uuid.v7()`) instead of left to
Postgres' `gen_random_uuid()` default: the overlay address is a function
of the id, so the id has to be known before the row is written.

## 4. Overlay IP assignment: deterministic, not tracked state

`control_plane/wireguard.overlay_ip(region_index, node_id) -> String`
(pure function, unit-tested in `test/control_plane/wireguard_test.gleam`)
computes `10.100.<region_index>.<node_octet>` from the region's index and
a byte of the node's UUID. No allocation table, no "next free IP"
counter, no risk of that state drifting from what's actually configured
on a node - the address is always re-derivable from data that already
exists.

`10.100.0.0/16` tops out at 255 regions (`region_index` 1-255, since 0
and 255 are reserved at the /24 level and `region_index` starts at 1)
- another "fine for now" scale limit, not solved further.

## 5. Reconciliation: `wg syncconf`, applied on a loop

`wireguard/reconcile.sh`:

1. Looks up its own `mesh_ip`/`wg_listen_port` (`self.sql`) and every
   other active node's mesh identity (`peers.sql` - `hostname`,
   `mesh_public_key`, `mesh_ip`, `wg_listen_port`), excluding itself.
2. Ensures the `wg0` link exists and has its overlay address (idempotent
   - safe to run repeatedly, not just once at boot).
3. Builds a complete peer config from scratch and applies it with `wg
   syncconf`, which diffs against the kernel's live state itself and
   applies atomically - existing tunnels to peers still present aren't
   dropped and rebuilt, and peers no longer in the list (decommissioned
   or removed) are pruned automatically.

Every peer gets `PersistentKeepalive = 25` - nodes are commonly behind
NAT (cross-region cloud VMs), and without it an idle tunnel silently
drops.

**Prototype limitation, stated explicitly**: `reconcile.sh` talks to
Postgres directly via `psql`, not through a real control-plane API or the
node agent - neither exists yet (node agent: Backlog; control-plane API:
still a placeholder, `control_plane/api.gleam`). `peers.sql`/`self.sql`
are written so the *query shape* carries over once a real distribution
channel replaces *how* this data is fetched - see the task's own
dependency note about folding this into the node agent later.

**Not in scope**: actually calling `bootstrap.sh`'s output into a
registration API call. There is no API to call yet.

## 6. Verification

Two real Docker containers on the control plane's own Docker network
stood in for "two nodes in different regions" (no multi-region
infrastructure exists yet - "Set up staging multi-region infrastructure"
is still Backlog, exactly as the task brief anticipated). Each container:
`alpine` + `wireguard-tools`/`iproute2`/`postgresql-client`/`tcpdump`,
`--cap-add=NET_ADMIN` (WireGuard's kernel interface works fine in an
unprivileged-otherwise container with just that capability - no
`SYS_MODULE`/kernel module loading needed; WSL2's kernel has WireGuard
built in). Registered into the real control-plane Postgres as `eu-test`/
`us-test` regions with a real node row each (real generated keypairs,
computed `mesh_ip` following §4's scheme: `10.100.1.10` and
`10.100.2.10`).

Ran the actual verification checklist from the task brief:

- **`bootstrap.sh` on both**: each generated a real keypair
  (`7FIu9O5.../EuNIwPx...`, truncated), private keys stayed on their own
  containers.
- **`reconcile.sh` on both**: `wireguard/reconcile.sh: synced 1 peer(s)
  on wg0` on each.
- **`wg show` on both**: a real, recent handshake -
  `latest handshake: 23 seconds ago`, correct peer public key, correct
  `AllowedIPs` matching the other side's overlay `/32`.
- **`ping` each way over the overlay IPs**: `10.100.1.10 <-> 10.100.2.10`,
  0% packet loss both directions.
- **`tcpdump` on the underlying interface while pinging**: every captured
  packet was `UDP ... length 128` on port 51820 between the containers'
  real (non-overlay) addresses - no ICMP, no plaintext, visible at all.
  The ping traffic is only visible as opaque encrypted UDP.
- **Kill/restore + reconcile**: decommissioned one node in the registry
  (`decommissioned_at = now()`), re-ran `reconcile.sh` on the other -
  `synced 0 peer(s)`, and `wg show` confirmed the peer section was gone
  entirely, no leftover stale config. Restored the node and re-ran
  `reconcile.sh` - `synced 1 peer(s)`, handshake re-established
  (`latest handshake: Now`), ping worked again immediately. No manual
  WireGuard config editing at any point - only registry state changes
  followed by the same reconcile script.

Test containers and registry rows were removed after verification; none
of this is left running.

### A bash gotcha worth recording

`reconcile.sh` initially failed inside the container with a bash parse
error (`unexpected EOF while looking for matching`) that made no sense
given `bash -n` reported the file as syntactically valid. Root cause: a
bare apostrophe inside a `${VAR:?message}` parameter-expansion message -
`"this node's id"` - even though the whole thing was inside double
quotes. Bash's brace-matching for the `word` part of `${var:?word}` does
its own local quote tracking independent of the outer double quotes, so
the lone `'` started a quoted context that never closed, and bash kept
consuming the rest of the file looking for its match - only reporting
the error once it hit EOF, at whatever the last line happened to be.
Fixed by rephrasing to avoid the apostrophe. Worth remembering for any
future `:?`/`:-`/`:=` parameter-expansion messages in this repo's shell
scripts.

## 7. Explicitly out of scope / deferred

- **Erlang distribution over the mesh** - the next step, not this task.
  `docs/clustering.md`'s connections don't route over `wg0` yet.
- **Real node registration flow** (bootstrap -> control plane) - blocked
  on the node agent or a control-plane API existing.
- **Security-group/firewall automation** for UDP 51820 between regions -
  infrastructure-as-code for real cloud accounts is a separate concern
  from this task's node-side automation.
- **MTU tuning** - WireGuard adds ~60 bytes of overhead; if the
  underlying path already has a reduced MTU (VPC peering, another
  tunnel), silent fragmentation is possible. Not hit in the Docker-bridge
  verification here, but worth checking against real cross-region cloud
  networking before depending on this in production.
- **Key rotation/revocation** - noted in the task brief as a real gap for
  a later security review of remote shell/auth subsystems, not solved
  here. Today, replacing a node's key means updating `mesh_public_key` in
  the registry and letting `reconcile.sh` pick up the change on its next
  run on every *other* node - there's no forced/immediate revocation
  path.
- **Hub-relay topology for scale beyond full mesh** - see §1.
