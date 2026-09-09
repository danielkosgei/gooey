# Distributed Erlang connectivity between control plane and nodes

Status: **implemented**. This documents the design behind
`src/control_plane/clustering.gleam` and its submodules, and the
decisions the task brief explicitly asked to be made and flagged rather
than guessed.

## 1. Shape

```
clustering.supervised(names)                    <- one_for_one
├── node_factory (factory_supervisor, simple_one_for_one)
│   ├── node_connector for node A
│   ├── node_connector for node B
│   └── ...
└── manager
```

- **`node_connector`** (one per registered node): owns that node's
  connection lifecycle - `disconnected -> connecting -> connected ->
  backoff -> connecting -> ...` - authenticates via that node's cookie,
  and reconnects with jittered exponential backoff on failure or
  disconnect.
- **`node_factory`**: a `gleam_otp` `factory_supervisor`
  (`simple_one_for_one`) that starts/supervises connectors on demand.
  Exists as a distinct child from `manager` so connectors are supervised
  independently of the bookkeeping that starts them.
- **`manager`**: reads the registered-node list from persistence, starts
  a connector for anything missing, stops (`Shutdown`) connectors for
  anything that's disappeared (decommissioned/deleted), and answers
  status queries. Re-derives this from the database on every reconcile
  rather than trusting its own in-memory `Dict` - see §5.

## 2. State machine

```mermaid
stateDiagram-v2
    [*] --> Disconnected
    Disconnected --> Connected: connect succeeds
    Disconnected --> Backoff: connect fails
    Connected --> Backoff: nodedown
    Backoff --> Connected: connect succeeds (after timer)
    Backoff --> Backoff: connect fails (after timer)
```

`Connecting` exists in the type (`node_connector.ConnectionState`) but
isn't reachable in this diagram - the connect attempt is synchronous, so
external observers (a `GetStatus` call) never actually see it; it's kept
for if connecting becomes asynchronous later.

## 3. Decisions made now, per the task brief

### 3a. Cookies: per-node, not global

`nodes.dist_cookie` (migration `20260909121440-add_node_dist_cookie.sql`)
is a column on each node, not a single control-plane-wide secret set via
`erlang:set_cookie/1`. `node_connector` calls `erlang:set_cookie(Node,
Cookie)` - the two-argument form that overrides the cookie used for one
specific peer - before every connect attempt.

**Why:** a leaked cookie exposes exactly one node's connection, not the
whole fleet's. This is also what the later audit/authz tasks will expect:
revoking or rotating one compromised node's access shouldn't require
restarting every other connection.

**Rotation:** not implemented yet (no `nodes.rotate_cookie` wrapper). The
column and the per-connect `set_cookie` call are what make rotation
possible without restarting the control plane later - update the row,
have the connector re-read it (today it reads it once at actor start; a
future change would re-fetch on reconnect, or have `manager` restart the
connector on a cookie change) - but building that flow now is out of
scope for this task.

### 3b. Hidden connections, to prevent unwanted mesh formation

`node_connector.real_connect` uses `net_kernel:hidden_connect_node/1`, not
the plain `connect_node/1`.

**Why:** distributed-Erlang connections are transitively visible by
default - connecting the control plane to node A and node B would let A
and B see each other's presence through the control plane, forming a
mesh across data-plane nodes that should stay isolated from each other
(different tenants, different trust boundaries). A hidden connection
avoids that: the control plane can talk to each node, but the nodes don't
end up seeing each other as a side effect of both being connected to us.

### 3c. TLS distribution: deferred to the WireGuard mesh task

Distributed-Erlang traffic here is cleartext cookie-based auth, not
encrypted. `-proto_dist inet_tls` was considered and explicitly **not**
built now - it would mean inventing a certificate generation/rotation and
per-node distribution story for a task that's about connection
*lifecycle*, not transport security, and the "Design and provision
WireGuard mesh for data-plane nodes" task is exactly where that transport
security question belongs. Once that mesh exists, connections here run
over it and the cleartext-on-the-wire exposure closes.

**Until then:** this is a real gap if nodes ever communicate over
anything other than a trusted private network. Don't deploy against
untrusted networks before the WireGuard task lands.

## 4. Verification approach and its limits

The task brief asks for integration tests simulating join/leave/
partition/flapping using real BEAM nodes (`peer`/`ct_slave`). That was
attempted and hit an environment-specific wall worth recording: in this
sandbox, `epmd` registration and a raw TCP connection to another node's
distribution port both succeed, but the actual distribution *handshake*
between two independently-started BEAM VMs never completes (`net_adm:ping`
returns `pang`) - including with IP-based node names that bypass hostname
resolution entirely. Erlang's own `peer` module hangs the same way trying
to spawn a second node here. Basic OS process spawning
(`os:cmd`/`open_port`) and a *second* real distributed node's `epmd`
registration both work fine in isolation - it's specifically two-VM
handshakes that don't complete in this environment.

Given that, `test/control_plane/clustering/node_connector_test.gleam`
tests the connector against an **injected `ConnectFn`** instead of real
distributed Erlang:

- Join, leave (`nodedown`), partition-then-heal, and flapping are all
  exercised by controlling what the injected connect function returns and
  by sending the connector's own `NodeUp`/`NodeDown` messages directly -
  which hit the exact same `handle_message` code a real
  `net_kernel:monitor_nodes` event would, just from a different source.
- Backoff growth/cap is tested as a pure function
  (`node_connector.backoff_cap_ms`), independent of any actor or timing.
- `cookie_mismatch_and_unreachable_fail_identically_test` is the closest
  this suite gets to a real check: it makes the test runner itself a live
  distributed node and calls the *real* `real_connect` against a
  nonexistent node, demonstrating the exact ambiguity distributed Erlang
  has by design (see §3b's neighbour concern and the note below) - it
  does not prove a live cookie mismatch against a *reachable* node is
  rejected, since two reachable nodes never got established here.

**Before depending on this in production**, verify real node-to-node
connectivity - two genuine BEAM nodes, matching and mismatched cookies -
on a target without this sandbox's networking quirk: a real data-plane
node, or plain CI/Linux without whatever is specific to this setup.

### The cookie-mismatch/unreachable ambiguity

Distributed Erlang cannot distinguish "the node is unreachable" from "the
node is reachable but the cookie didn't match" - both `connect_node` and
`hidden_connect_node` return `false` in either case, with no further
detail available to the caller. Downstream consumers (scheduler,
autoscaler, anything alerting on connection failures) need to treat these
as the same signal - "this node isn't usable right now" - rather than
assuming they can tell configuration problems apart from network/node
failures. `node_connector`'s `last_error` string says "unreachable, or
cookie mismatch" for exactly this reason, rather than picking one
explanation.

The same ambiguity applies to `nodedown`: distributed Erlang can't tell a
crashed node from a network partition. `node_connector` doesn't try to
distinguish them either - both just mean "not connected right now, retry
with backoff."

## 5. Control-plane restarts

`manager` keeps no state that isn't rebuilt from persistence: on start it
sends itself `Reconcile`, which lists every non-decommissioned node
(`nodes.list_all`) and starts a connector for each. A restarted control
plane - empty `Dict`, fresh process - ends up in the same place as one
that's been running for a week, because both derive their connector set
from the same query. If the query fails (e.g. the DB pool hasn't finished
connecting yet on a cold boot), `manager` retries the reconcile after a
short delay instead of crashing the supervisor over a startup race.

## 6. What's deliberately out of scope here

- **Cookie rotation/revocation flow** - see §3a.
- **A shared node-event dispatcher** - every connector independently
  calls `net_kernel:monitor_nodes(true)` and filters by its own target
  node. Fine at the node counts this control plane deals with; a shared
  dispatcher would be worth it if that changes (see the module doc
  comment in `node_connector.gleam`).
- **Split-brain across multiple control-plane instances** - this design
  assumes one control plane managing the fleet. Two control planes racing
  to connect/manage the same node is a distinct problem, not addressed
  here.
- **TLS distribution** - see §3c.
- **The CRDT-backed shared state / global process registry** that a later
  task builds - it sits on top of the connectivity this module provides,
  it isn't part of it.
