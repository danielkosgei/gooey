# Health-aware failover at the edge

Status: **implemented and verified under failure** for process death, a node
that stops answering, a node that can't be connected to, and a node marked
unhealthy while still alive (§8). **Not run**: a Firecracker VM stop and a
WireGuard partition against real hardware - the harness is built for them,
but they need a KVM host and root (§9).

This builds on `docs/edge-routing.md` (the routing table) and answers one
question: when a node goes bad, what happens to the traffic?

- the edge stops sending it **new** requests - on what the control plane says,
  and on what the edge itself sees, whichever comes first;
- requests **in flight** on it are moved: safe ones are retried on another
  target, unsafe ones fail with a clear answer instead of being silently
  repeated;
- a node that comes back is let in gradually.

## 1. The open question, answered: the control plane did not track node health

`nodes.health_status` existed and the scheduler required `Healthy`
(`deploy.gleam`), but **nothing wrote it** outside tests, and the clustering
connection state lived only in actors' memory. So this task includes the
control plane's half (§2).

## 2. The health contract

A node is `healthy`, `draining` or `unhealthy`. It reaches the edges as the
state of each of its instances' targets - the same versioned, push-plus-resync
channel as everything else the edges route by:

| The node | Its running instances become | The edge |
|---|---|---|
| connected (`health_status = healthy`) | `ready` | routes to them |
| marked `degraded` by an operator, or decommissioned | `draining` | no new connections; open ones finish (§6) |
| not reachable (`unreachable`) | `unhealthy` | no new requests; in-flight ones aborted and moved; idle connections closed; upgraded connections told to go away |

A `starting` or `draining` instance keeps that state whatever its node's
health, and a **hot upgrade is never a failure**: it changes an instance's
release, not its node's health (`a_hot_upgrade_is_never_an_unhealthy_target_test`).

**Where node health comes from** (`clustering/health.gleam`): a node whose
distributed-Erlang connection is up is `healthy`; one that is down or backing
off is `unreachable`. It leaves alone what it must: a node an operator set to
`degraded`, and decommissioned nodes. It writes through `nodes.update_health`,
which rings the edges' doorbell, so a change reaches them in about 100 ms.
(A new node starts `unreachable` and is routable once it has connected.)

**Generations.** Every update carries the gateway's `epoch` and a sequence
number per route that only increases within it (`docs/edge-routing.md` §2):
an edge drops a stale or reordered update and replaces everything on a
snapshot. That is the monotonically increasing generation the brief asks for.

**Push, with a safety net.** Pushes can be missed, so the gateway also looks
every 30 s and sends every edge the whole table.

**Fail-static.** If the control plane is unreachable - a restart, a netsplit,
an unreadable database - every edge keeps its last table and its own breaker
state and goes on serving; nothing empties the pool
(`losing_the_control_plane_keeps_the_routing_table_test`,
`a_gateway_that_cannot_read_the_database_leaves_the_edges_table_alone_test`).

**The slow signal, and why the edge doesn't wait for it.** Distribution
notices a dead *process or host* when its connection closes (immediately), but
a *silent* node - a partition, a paused VM - only when its heartbeat gives up
(`net_ticktime`, 60 s by default). A control-plane signal can lag by seconds
to a minute. So the edge has its own, fast one (§3). Lowering `net_ticktime`
on the control plane and nodes (to 10-15 s) makes the backup faster at the
cost of more heartbeats; it is not required.

## 3. What the edge sees for itself (`edge_proxy_health`)

Passive detection, per target, from what happens on the wire:

- **Failures** that count: connection refused, timed out or unreachable;
  connection closed or reset *before an answer* (on a new connection - an old
  pooled one may merely have been closed while idle); no answer within the
  response timeout. Any response, whatever its status, is a success.
- **The circuit breaker.** After `breaker_failures` (3) *consecutive* failures
  the target is **open**: not a candidate for new requests. One success while
  merely failing resets the count.
- **When it opens**, immediately: requests waiting on it have their sockets
  closed (so they fail over now, not at a timeout), its idle pooled connections
  are closed, and its upgraded connections are told to reconnect (§5).
- **Re-admission with hysteresis.** After a cooldown (3 s) the edge probes the
  target with plain **TCP connects** every 500 ms - never with user requests,
  so a node that is still dead costs no one a failed request - and lets it back
  in after `breaker_successes` (2) in a row, **slow-started** (§6). A failed
  probe doubles the cooldown (up to 30 s). And a target that is let back in
  and fails *again within 30 s* is out for twice as long as last time. So a
  flapping node, or one that accepts connections but never answers (which
  passes a connect probe), is tried ever more rarely instead of bouncing in and
  out (`a_flapping_node_is_not_let_back_in_each_time_it_blinks_test`).
- **Timeouts**: connect 2 s (a node that never answers a SYN holds a request
  at most this long before it is tried elsewhere) and response 60 s - lower the
  latter where responses are quick; it is how a silent node with open
  connections is noticed.

### Which view wins (split-brain)

A target takes traffic only if **both** agree:

- the control plane's **"unhealthy" always wins** - even if the edge can still
  reach the node: new requests stop at once and what is in flight is moved. The
  cost of a false positive is a short, clean failover, and the control plane
  sees things an edge can't (a node it has decided to retire, a failed health
  check);
- the control plane's **"healthy" never overrides what the edge has just seen
  fail**: a target the edge's breaker has open stays out until its own probes
  let it back, however healthy the control plane thinks it is. The edge is the
  only party that knows whether it can reach the node.

Each edge keeps its own breaker; they don't share state (an edge that can't
reach a node the others can is exactly the case this protects).

## 4. Failing over a request (`edge_proxy_router`)

When a request fails *before a byte of the response went to the client*, the
router may try it on another target - the next candidate, never one it already
failed on - at most `max_attempts` (3) in all. Whether it may:

| The failure | The request | |
|---|---|---|
| connection **refused / timed out** (nothing was sent) | any method | retried |
| closed, reset or no answer **after the request was sent** | `GET`, `HEAD`, `OPTIONS`, or carrying an `Idempotency-Key` | retried |
| the same | any other (`POST`, ...) without a key | **502 / 504 with a body saying it was not retried** - repeating it could do its work twice |
| any | a body too big to have been buffered (streamed) | not retried (the body can't be sent again), unless nothing was sent yet (a connect failure) |
| any | no other candidate | 502 / 504 |

Request bodies up to `body_buffer_limit` (64 KB) are read before the request
is sent, so they can be sent again; bigger ones are streamed.

**The retry budget** (`retry_budget_percent` 10, floor `retry_budget_min` 20):
retries over the last 10 seconds are limited to 10% of the requests of those
10 seconds, and at least 20, so a failing node can't multiply the load on the
rest. Past it a request fails instead
(`retries_are_limited_so_a_failing_node_cannot_multiply_the_load_test`). Two
exceptions, deliberately: a retry after the edge itself **aborted** a request
(§3 - it ejected the target) doesn't spend the budget, because it is bounded
by what was in flight, one retry each, never a storm; and a retry on a fresh
connection to the *same* target after a stale pooled one failed isn't a failover.

When nothing is routable at all the answer is **503** with `Retry-After`.

## 5. In-flight, and what can't be moved

- Plain requests waiting on a target that leaves rotation (breaker open, or the
  control plane says unhealthy) are **aborted** - their socket is closed from
  outside - and retried or failed per §4 at once; they don't wait out a timeout
  on a dead node.
- **WebSockets and other upgraded connections can't be moved.** On a target
  leaving rotation they are closed with WebSocket code 1001 "going away" so the
  client reconnects (to a ready target); on a node that has actually died they
  simply break. They are counted on their own (`gooey_edge_websockets_closed_total`)
  and excluded from the 5xx objective.
- A response that has already started is never retried: the stream is cut.

## 6. Draining and rejoin

**Draining** is what `docs/edge-routing.md` §6 already does for a cold deploy:
no new connections, requests in flight finish, upgraded connections get a
drain timeout and then 1001. A node marked `degraded` uses the same path, and a
drain that is called off (the node is healthy again) is cancelled.

**Rejoin - slow start.** A target that comes back - the control plane marks the
node healthy again, or the breaker lets it in - takes a share that grows from
5% to its full share over `slow_start_ms` (10 s), by being a candidate with a
probability equal to its weight. A node that returns doesn't take a thundering
herd (`a_node_that_comes_back_rejoins_gradually_not_all_at_once_test`). A target
added fresh (a scale-up, a new release) takes its full share at once: the
scheduler's health check came first.

## 7. Configuration

Environment variables of the edge; defaults in `edge_proxy_config`:

| Variable | Default |
|---|---|
| `GOOEY_EDGE_CONNECT_TIMEOUT_MS` | 2000 |
| `GOOEY_EDGE_UPSTREAM_TIMEOUT_MS` | 60000 |
| `GOOEY_EDGE_BREAKER_FAILURES` / `_SUCCESSES` | 3 / 2 |
| `GOOEY_EDGE_BREAKER_COOLDOWN_MS` / `_MAX_COOLDOWN_MS` | 3000 / 30000 |
| `GOOEY_EDGE_PROBE_INTERVAL_MS` / `_PROBE_TIMEOUT_MS` | 500 / 1000 |
| `GOOEY_EDGE_MAX_ATTEMPTS` | 3 |
| `GOOEY_EDGE_RETRY_BUDGET_PERCENT` / `_MIN` | 10 / 20 |
| `GOOEY_EDGE_BODY_BUFFER_LIMIT` | 65536 |
| `GOOEY_EDGE_SLOW_START_MS` | 10000 (0 turns it off) |

Metrics (`gooey_edge_*`): `upstream_failures_total{reason}`, `retries_total{reason}`,
`retry_budget_exhausted_total`, `breaker_events_total{event}`,
`inflight_aborted_total`, `targets_out_of_rotation`, plus everything in
`docs/edge-routing.md` §8. Errors are measured at the edge's *clients* in the
tests; a node that dies can't report its own failures.

## 8. Verification

### The objective, written down before the first result

```
Traffic   200 requests/s across 6 instances on 3 nodes; 1 request in 10 a POST
          (not idempotent), the rest GET.
Kill      one node (2 instances) goes away mid-traffic.
GET       <= 0.1% errors over the 10 s around the kill (5 s either side), and
          0 errors once failover has completed - 3 s after the kill.
Failover  from the kill to the last error of any kind: <= 3 s.
POST      not replayed once their bytes reached a node that then died, so some
          in flight at the kill are lost: reported separately, bounded (<= 6),
          and only in the first 1.5 s.
Excluded  WebSockets and other upgraded connections (they can't move).
```

An "error" is a 5xx or no answer at all. The tests assert this
(`failover_test.gleam`, `assert_slo`), so a regression fails in CI.

### Results

From the tests' own reports (`FAILOVER REPORT` lines in the test log; Linux).
Each run prints its own; these are typical:

| Scenario | Requests | GET errors | POST lost | Failover | Notes |
|---|---|---|---|---|---|
| **Process death** of a node mid-traffic (200 rps) | ~2600 | **0** | 0 | 0 ms | refused connections; 6 retries covered the gap |
| **Node stops answering** (connections open, silence; 500 ms timeout) | ~2400 | **0** | 3 | ~0.6 s | GETs wait one timeout and succeed; 25-28 in-flight aborted when the breaker opened |
| **Control plane marks a live node unhealthy** | ~1460 | **0** | 0 | - | no request reached it after the mark; nothing failed |
| **Marked unhealthy with 34 requests in flight** | ~600 | **0** | 0 | - | all 34 aborted and moved (not waited for) |
| **Kill with requests in flight** (slow requests) | ~900 | **0** | 6 | 0 ms | the 6 POSTs whose bytes had gone to the dead node are the reported loss; every in-flight GET was retried |

Also verified:

- **No connectable address** (`start_blackhole`: a connect gets no answer, like a
  stopped VM or a partition): 0 errors, GET *and* POST - nothing was sent, so
  everything is retried.
- **Which requests are retried** (reset-after-read instance): a GET is; a POST
  is a 502 whose body says why; the same POST with an `Idempotency-Key` is; a
  streamed body isn't.
- **Hysteresis**: a node blinking up and down six times never took a user
  request.
- **Rejoin**: slow start measured (under 20% of the requests in the first
  1.5 s after returning, where a full member of 2 in 6 takes a third; over 20%
  after the ramp).
- **Database-driven** (`flow_test`, real Postgres and gateway): a node recorded
  `unreachable` is out of rotation in under 1.5 s with 0 GET errors and nothing
  new reaching it, and rejoins when healthy; a `degraded` node drains; a node
  killed is covered by the edge alone and later confirmed by the health actor;
  WebSockets on an unreachable node are told to reconnect and land elsewhere.

### The failure modes you listed

| | |
|---|---|
| Process kill | done: the node's apps are killed - every connection to them breaks. |
| Node unreachable / silent | done at the TCP level: a node that accepts and says nothing (paused-VM-like) and one whose connects get no answer. |
| Marked unhealthy but alive | done. |
| **VM stop through the Firecracker node agent** | **not run** - needs a KVM host. |
| **WireGuard partition** (block the peer) | **not run** - needs root and a real mesh. |

The last two are not different *to the edge* from the silent-node and
no-connect cases above (a stopped VM's tap device drops what it is sent; a
blocked WireGuard peer drops it in the tunnel), which is what those tests
reproduce. But they have not been run against the real thing. The harness
(`open_loop`, the 1-second error buckets, `assert_slo`) is what a bare-metal
run would use: start the load, stop a VM with node-agent's API or drop the
peer with `wg set ... remove`/`iptables`, and apply the same objective.

## 9. Not done / known gaps

- The two failure modes above on real hardware.
- **Probes are TCP connects**, so a node whose app accepts and then hangs passes
  them: slow start and the doubling cooldown bound the exposure (a few POSTs per
  rejoin, fewer each time), but an application-level health probe - from the
  scheduler or the edge - is the real fix.
- **Breakers are per target, not per node**: a node with several instances is
  ejected once for each (the control plane's node-level signal covers the node at
  once; the edge's own detection takes `breaker_failures` per instance, usually
  hidden by retries).
- **The retry budget is a window**, not concurrency-based: in the first moments
  of traffic only the floor applies (a burst of failures at start-up can exceed
  it).
- **A response that has begun** is not recovered if its node dies: the stream
  is cut. Idempotent range-retry isn't attempted.
- **The control plane writes node health from connection state once a second**;
  a connection that dies silently is believed up until `net_ticktime`.
- **Aborting for a false "unhealthy"**: if the control plane is wrong about a
  live node, in-flight POSTs on it are lost (§3's rule: unhealthy wins).
- **Windows**: the failure tests assume Linux TCP; Windows reports a refused
  connect only after retrying the SYN (~1 s), which makes timing assertions
  about refused connections flaky there.
