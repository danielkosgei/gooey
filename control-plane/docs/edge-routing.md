# Routing requests to an instance

Status: **implemented and verified** with real sockets, a real database and
real fake-app instances, through cold rolling deploys, hot upgrades and
rollbacks (§10). Not yet run in front of real Firecracker VMs on other hosts
(§11 - the mesh doesn't route to guests yet).

After TLS (`docs/edge-tls.md`), the edge proxy has a decrypted request and no
idea who it's for. This is the step that finds out: the request's host names
an app; the app has instances; one of them that is ready gets the request -
or, for a WebSocket, the connection for life.

```
 client ──TLS──▶ edge ─ host ─▶ route ─▶ ready target ──HTTP/1.1──▶ instance (VM)
                  │      ▲
                  │      └── routing table (ETS): pushed by the control plane,
                  │          never fetched per request
                  └── certificates, challenges (docs/edge-tls.md)
```

## 1. The routing table (`edge_proxy_table`)

In ETS in the edge, read on the request path with no message to any process:

- **hosts**: `shop.example.com` → a **route**, `{app id, port}` - the app, and
  the port its domains say it listens on.
- **routes**: a route → its **targets**, one per instance the scheduler knows
  of, in one of three states:

| State | Meaning | Takes new connections? |
|---|---|---|
| `starting` | The instance is being booted and health-checked. | No |
| `ready` | Running: the scheduler's health check passed. | Yes |
| `draining` | A newer release took over. | No - the ones it has finish |

An instance that has stopped or failed is not a target. A target is
`{id, node, address, port, state, release}`: `release` is the version it
runs, and is the only thing that changes in a hot upgrade.

An app with a domain but no live instances still has its route (with no
targets), so a request gets "nothing is serving" (503) rather than "no such
app" (404).

## 2. Keeping it current

**What the control plane sends** (`edge/gateway.gleam` → the edges'
`edge_proxy_control`; wire format in `control_plane_edge_gateway_ffi.erl`):

- a **snapshot** when an edge subscribes, and again to every edge on every
  resync: the whole table, replacing what the edge has;
- then **updates**: a route's *whole target list* at the next sequence
  number, hosts added or removed, a route that is gone.

Updates carry the gateway's **epoch** (new each time the gateway process
starts) and a **sequence number per route** (and one for the host list) that
only increases within an epoch. The edge applies an update only if it is
newer than what it holds, for the current epoch: a duplicate or a late one
changes nothing, and one from an older gateway process is dropped. A
snapshot is applied unconditionally - it is how a new epoch starts.

Because an update is a route's whole list, "target added", "ready",
"draining" and "removed" are not separate events that could be lost: the edge
derives them from the difference between consecutive lists
(`edge_proxy_table:apply_group/5` returns them). A hot upgrade is a target
whose release changed - an *update*, never a removal followed by an add.

**What triggers an update.** The gateway is not told what changed; it is told
*something* did. The persistence functions that change instances
(`create`, `update_status`, `update_release`) and domains (`attach`,
`detach`) ring a doorbell (`persistence/routing_signal`) - so a deploy, a hot
upgrade, a rollback, a restart and attaching a domain all reach the edges
without each knowing about edges. After 50 ms of quiet (a deploy's burst of
changes is one look) the gateway re-reads the routing data
(`persistence/sql/list_routable_*.sql`), builds the new view
(`edge/routing.gleam`, pure) and sends the difference.

The ordering inside an update batch is chosen so a request never lands on a
half-applied change: a new app's targets arrive before its hosts, and a
removed app's hosts go before its route.

**The safety nets.**

- **Resync every 30 s**: the gateway looks again whatever rang, and sends
  every edge the full table. A missed doorbell, a lost message or an edge
  that missed an update is repaired within that.
- **Replacing is hitless.** A full snapshot inserts the new entries first and
  deletes the stale ones after. (An earlier version cleared the table and
  refilled it: every request that arrived in that moment, on every resync,
  was a 404. `replacing_the_whole_table_never_shows_readers_a_gap_test`.)
- **The control plane going away does not empty the table.** If the edge
  loses the gateway (a restart, a netsplit) it logs loudly, keeps serving
  exactly what it has - routes and certificates - and resubscribes with
  backoff to the same or another control-plane node.
- **A gateway that can't read the database stays silent.** A snapshot
  replaces what an edge has, so one built from a failed read would take its
  working table away. Instead the gateway says nothing, remembers who asked,
  and answers as soon as it can read.

## 3. A request (`edge_proxy_router`)

A cowboy middleware, the only one. Over HTTP/1.1 and HTTP/2 alike:

1. **Host**: the Host (or `:authority`), lowercased, without port or trailing
   dot. An IP literal, an empty host or anything that can't be a DNS name:
   **400**.
2. **The certificate must cover it.** The TLS server name (SNI) is recorded
   for each connection (`edge_proxy_tls`). A request whose Host needs a
   different certificate than the one the connection was made with - or
   whose connection got the default certificate because the name had none -
   is **421 Misdirected Request**, and nothing is forwarded. A wildcard
   certificate covers every name it matches, so one connection may carry
   several of them (HTTP/2 clients coalesce this way).
3. **Route**: host → route, from the table. Unknown: **404**.
4. **Target**: `edge_proxy_select:pick/3` over the route's *ready* targets
   (§4). None ready: **503** with `Retry-After`.
5. **Forward** (§5), or splice, for an upgrade (§6).

| Status | When | Body says |
|---|---|---|
| 400 | No usable Host | nothing about the platform |
| 404 | No app has the host | " |
| 421 | The connection's certificate doesn't cover the host | " |
| 503 | The app exists, no ready target (`Retry-After`, 5 s) | " |
| 502 | The instance refused the connection, hung up, or sent garbage - and the request couldn't be tried elsewhere | no address, port, instance or mesh IP; says why it was not retried |
| 504 | The instance didn't answer within the timeout (60 s) | " |

Every response carries an `X-Request-Id` made by the edge.

## 4. Choosing a target (`edge_proxy_select`)

`pick(Route, Targets, Ctx) -> {ok, Target} | {error, no_ready}` is the whole
contract, and the module that implements it is a `persistent_term`
(`edge_proxy_selector`), so **health-aware failover can bring its own policy
without touching the request path**. Today's: a valid affinity pin (§6) if
its target is ready, otherwise round-robin over the ready targets, with an
atomic counter per route.

Only `ready` targets are candidates, and only those the edge's own breaker
still lets traffic go to (`docs/edge-failover.md` §3), and not ones this
request already failed on. This is what makes a deploy safe - `starting` is not
up yet, `draining` takes no new connections - and what makes a bad node safe:
`unhealthy` takes nothing. A target that has just rejoined takes only a growing
share (slow start).

## 5. Forwarding (`edge_proxy_upstream`, `edge_proxy_pool`)

Clients speak HTTP/1.1 or HTTP/2; the instance is always spoken to in
HTTP/1.1, over **pooled, kept-alive connections**.

- **Streamed both ways.** A request body is read from the client in pieces and
  written on (chunked, if no length is known - which is what an HTTP/2 body
  or an HTTP/1.1 chunked body becomes); a response is relayed piece by piece
  by whatever framing the instance used (length, chunked with trailers, or
  close). A slow client slows the relay down instead of the edge buffering
  the download (a 60 MB download to a stalled client grows the VM by a few
  MB, not 60).
- **The pool.** Idle connections are parked per target in ETS and taken with
  an atomic `ets:take/2`; none on the path means a new connection. They are
  owned by the pool process (a socket closes when its owner exits, and request
  processes are short-lived); borrowers use them in passive mode. A
  connection the instance closed while idle is detected *before* a request
  is written to it; a reused connection that fails with a `GET`/`HEAD`/
  `OPTIONS` and no body is retried once on a fresh one; anything else
  isn't (the instance may have acted on it). A request that fails at an
  instance may also be tried on *another* one, within strict rules
  (`docs/edge-failover.md` §4). Up to 64 idle per target, 30 s
  idle. A target dropped from the table has its idle connections closed.
- **Headers.** Overwritten, never appended: `X-Forwarded-For` (the client's
  address), `X-Forwarded-Proto: https`, `X-Forwarded-Host`, `X-Request-Id`,
  `Host` (as the client sent it). Hop-by-hop headers - `Connection` and
  everything it names, `Keep-Alive`, `TE`, `Trailer`,
  `Transfer-Encoding`, `Upgrade`, `Proxy-*` - are dropped both ways; what a
  client claims about `Forwarded`/`X-Real-IP` is dropped. A header that
  could end a line early is refused. Multiple `Set-Cookie` pass through
  untouched.
- **HTTP/2 → HTTP/1.1.** Pseudo-headers become the request line and `Host`;
  header names are lowercase (case-insensitive in HTTP/1.1).
  WebSockets over HTTP/2 (RFC 8441) are **not supported** (the extended
  CONNECT setting is off, so clients use HTTP/1.1 for WebSockets).

## 6. WebSockets and other upgrades (`edge_proxy_splice`)

On `Upgrade`, a target is chosen **once**, a fresh connection is made to it,
and if it answers `101` the two sockets are joined for the rest of the
connection's life (one process, `{active, once}` relaying in each direction,
so a slow side slows the other and nothing queues). That connection is pinned
to its instance by construction; either side closing closes both; an idle
upgraded connection is closed after 10 minutes. Any answer other than `101`
is relayed to the client as an ordinary response.

**Reconnect affinity.** The handshake response sets a `gooey_affinity` cookie
(`Secure; HttpOnly; SameSite=Lax`, a day). Its value is a keyed hash
(HMAC-SHA256 under `GOOEY_EDGE_AFFINITY_SECRET`) of the route and target: the
edge recognises a cookie by computing the value for each ready target of the
route and comparing, in constant time. So it reveals no id or address, can't
be forged, and can't be pointed at another route's target. A pin to a target
that is no longer ready simply matches nothing and the request is routed
normally. (Set the same secret on every edge so a reconnect works wherever it
lands; without one each edge makes its own and logs it.)

**Draining.** A target that starts draining (a cold deploy's cutover) takes no
new connections, and every upgraded connection open on it is tracked
(`edge_proxy_conns`, each registered before the client is told the upgrade
happened):

- when its last one closes the target is **dropped from the table**, and its
  idle pooled connections closed;
- if some are still open at the **drain timeout** (5 min by default) they are
  closed with WebSocket code **1001 "going away"** so the client reconnects -
  to a ready target; a few seconds later whatever is left is cut;
- the 1001 frame is written **between frames, never inside one**: the
  instance's stream is followed frame by frame, and if one is half-sent the
  edge waits for it to end (`a_socket_is_closed_going_away_between_frames_
  never_inside_one_test`);
- the control plane never stops a draining instance today (`deploy.gleam`
  leaves that to a later task), so it goes on listing it as draining; the edge
  ignores a draining target it doesn't already have, so a target it dropped
  doesn't come back.

An instance that the control plane removes (stopped) has its open connections
closed the same way, at once.

## 7. Deploys

**Cold rolling deploy** (`deploy.gleam`): new instances are created
`starting` and are not routed to. When their VMs pass the health check they
become `running` - `ready` at the edge, within a moment (the doorbell, then a
50 ms debounce). At cutover the old instances become `draining`: new requests
no longer go to them, requests in flight finish, upgraded connections drain
as above. When the old VMs are stopped they leave the list.

**Hot upgrade** (`hot_rollout.gleam`): the instance stays `running`, and its
release changes (`instances.update_release`) when the upgrade becomes
permanent. For the edge: one target's `release` changed - nothing is removed
and re-added, so **no connection is disturbed**. Open WebSockets don't notice.

**Rollback**: the same transitions in the other direction (a hot rollback is
`update_release` back; a cold deploy that fails never marked anything
draining). No special handling.

**Ready means the scheduler said so.** `running` is set when node-agent
reports the VM running (`deploy.gleam`'s health check); the edge does not
probe the app itself. See §11.

## 8. Metrics

Prometheus text on `GOOEY_EDGE_METRICS_PORT` (loopback only: these name apps
and instances), `GET /metrics`:

| Series | |
|---|---|
| `gooey_edge_requests_total{app,target,class}` | requests answered by a target, by status class |
| `gooey_edge_errors_total{code}` | 400/404/421/502/503/504 the edge returned itself |
| `gooey_edge_websockets_active{app,target}` | open upgraded connections |
| `gooey_edge_websockets_total{app,target}` | ever opened |
| `gooey_edge_websockets_closed_total{reason}` | `going_away`, `idle`, `client_closed`, `drain_cut`... |
| `gooey_edge_routing_hosts`, `_groups` | table size |
| `gooey_edge_routing_epoch`, `gooey_edge_routing_version{app,port}` | the sequence last applied per route |
| `gooey_edge_routing_targets{app,state}` | targets per state |
| `gooey_edge_routing_sync_age_seconds` | time since the table was last updated or confirmed - **the lag**: it should never exceed the 30 s resync |
| `gooey_edge_pool_total{event}` | `connect`, `reuse`, `park`, `stale`, `expired`, `orphaned` |
| failover series | retries, breaker events, in-flight aborts: `docs/edge-failover.md` §7 |

## 9. Configuration

| Setting | Default |
|---|---|
| `GOOEY_EDGE_RETRY_AFTER_SECONDS` | 5 |
| `GOOEY_EDGE_DRAIN_TIMEOUT_MS` | 300000 |
| `GOOEY_EDGE_UPGRADE_IDLE_MS` | 600000 |
| `GOOEY_EDGE_UPSTREAM_TIMEOUT_MS` | 60000 |
| `GOOEY_EDGE_AFFINITY_SECRET` | random per edge |
| `GOOEY_EDGE_METRICS_PORT` | off |

The control plane's gateway: resync every 30 s, debounce 50 ms.

## 10. Verification

`edge-proxy` (`gleam test`; real sockets, no services; the fake apps are real
HTTP/1.1 servers that answer with `X-App-Id`/`X-Instance-Id`, and gun is the
HTTP/2 and WebSocket client):

- **`table_test`**: host normalisation; versioned updates (duplicate, late,
  other epoch); what each update amounts to (cold deploy, **hot upgrade is an
  update never a removal**, draining of an unknown target ignored, a dropped
  target stays dropped); selection ignores non-ready targets and shares evenly;
  affinity cookies (forged, tampered, truncated, other secret, other route,
  not ready); a full replace never shows readers a gap.
- **`routing_test`**: three apps routed by host; round-robin over ready only;
  a swappable selection policy; the table survives losing the control plane.
- **`forwarding_test`**: what the instance sees (set by the edge, spoofed
  `X-Forwarded-*` gone, hop-by-hop stripped) and what comes back; 404/502/503/
  504 and that none leaks an address; bodies of every framing (length,
  chunked over HTTP/1.1 and HTTP/2, trailers, HEAD); 20 MB each way; a slow
  client doesn't make the edge buffer; the pool (30 requests, one
  connection; concurrency; `Connection: close`; an instance that hung up on an
  idle connection); metrics.
- **`websocket_test`**: sticky for life (12 sockets; 30 pinging for 3 s);
  affinity reconnects, forged cookies ignored, pin to a drained target
  ignored; drain (existing sockets carry on, new ones go elsewhere, 1001 at
  the timeout, target dropped); 1001 between frames; removal; **hot upgrade
  and rollback with sockets open**; refused upgrade; idle timeout; metrics.
- **`rolling_test`**: three apps under continuous load over HTTP/1.1 *and*
  HTTP/2 through a full cold rolling deploy of one - instances that aren't
  ready hang up on anyone who reaches them, so any request that did would be
  an error - then a hot upgrade and its rollback: every request answered by
  the right app; none reaches a new instance before it is ready or an old one
  after it drains.
- **`tls_test`**: certificates, 421s, TLS versions, ALPN and HTTP/2, the HTTP
  listener.

`control-plane` (real Postgres; `test/control_plane/edge/`):

- **`routing_test`**: the view built from domains and instances, and its diff
  (pure).
- **`flow_test`**: the whole path from the database to the edge, with the real
  gateway and a real edge in the test VM, fake instances, and deploys driven
  through the persistence functions the real ones call (`instances.create`,
  `update_status`, `update_release`). Several apps (2, 1 and 3 instances) at
  once over both HTTP versions; a **rolling cold deploy under load** with no
  failed request and the ordering guarantees above, the edge following each
  change in well under 1.5 s; **hot upgrade and rollback with 20 WebSockets**
  pinging throughout (5 s by default; `GOOEY_EDGE_SOAK_SECONDS=300` for
  minutes), each seeing one instance only; a missed doorbell repaired by the
  resync; a gateway restart (new epoch) the edge resubscribes to with no failed
  request; a gateway that can't read the database leaves the table alone.
- `certs/edge_tls_test` (Pebble) now goes through this path too: its domains
  are routed to a running instance by the same table.

What is simulated rather than real: actually booting VMs needs Firecracker
and KVM (`deploy_test` and the bare-metal workflow cover that side); the
tests drive the same database transitions those deploys make.

## 11. Not done / known gaps

- **Reaching a guest from an edge on another host.** An instance's address is
  the guest side of its VM's tap device (`172.16.<node slot>.<vm slot>`,
  `routing.guest_ip`, matching node-agent's `tap_addresses`). The WireGuard
  mesh's `AllowedIPs` covers each node's `mesh_ip/32`, not its guest subnet,
  and nodes don't forward mesh traffic to their taps - so today an edge can
  only reach guests on its own host. This needs a mesh change (route the
  guest subnets, forward and NAT on the node), not a routing change: the
  address is one function (`gateway.Deps.resolve`).
- **"Ready" is the scheduler's word.** The edge does not probe the app, so an
  app that boots slowly after the VM reports running gets a 502 for its first
  requests. The place for it is the scheduler's health check (a TCP/HTTP
  probe of the app's port), not the edge.
- **Health-aware failover** is built: `docs/edge-failover.md`.
- **Draining instances are never stopped** by the control plane yet; the edge
  handles that (§6) but the VMs sit there.
- **No load awareness**: round-robin, not least-connections. (Requests in
  flight aren't tracked per target: a killed request process would leave a
  counter wrong, and the policy is replaceable.)
- **WebSockets over HTTP/2** (RFC 8441) are not supported.
- **Cowboy coupling.** `edge_proxy_tls` mirrors cowboy 2.13's `cowboy_tls`,
  and passing an instance's `Set-Cookie` through relies on the Req map's
  `resp_cookies`; cowboy is pinned exactly for that reason, and the tests
  would catch a change.
- **Connection limits.** Cowboy closes a keep-alive connection after 1000
  requests (gracefully; clients reconnect). No per-client rate limiting or
  connection caps.
- **One resync interval of staleness is the worst case**, not the usual:
  changes reach the edges in about 100 ms, and an edge that can't hear the
  control plane serves its last table until it can.
