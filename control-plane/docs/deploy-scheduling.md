# Deploy scheduler and placement engine

Decides which node(s) a new deploy (or a future autoscale event) should land
on, given the fleet's current per-node capacity. Purely a decision-making
layer - it doesn't provision anything itself; a deploy flow (not yet built)
is meant to call it, get back a `PlacementDecision`, and act on that.

## Two layers, deliberately split

- **`scheduling/placement.gleam`** - the actual algorithm, `place(request,
  nodes) -> Result(PlacementDecision, PlacementError)`. Pure: no I/O, no
  actor, no DB. Takes a plain `List(NodeCapacity)` and returns a decision or
  a typed error - trivially, exhaustively unit-testable against fixture
  data (see "Verification" below), independent of anything about how that
  list of nodes gets assembled in production.
- **`scheduling.gleam`** - a stateful actor wrapping it: owns a live
  `Dict(NodeId, NodeCapacity)`, serializes concurrent placement requests
  through its own mailbox, and reserves a successful decision's resources
  against its own view immediately (before replying) so a second concurrent
  request never sees stale, already-spoken-for capacity.

## Algorithm

1. Reject a non-positive `replica_count` outright (`InvalidReplicaCount`).
2. Filter nodes to the request's `RegionAffinity` - `AnyRegion` (every
   node eligible) or `SpecificRegions(List(RegionId))` (only nodes in those
   regions). If that leaves zero nodes, that's `NoNodesInRequestedRegions`
   - a distinct error from running out of capacity, deliberately: "the
   region has no nodes at all" (wrong region name, an unprovisioned region)
   is a different problem from "the region's nodes are just full," and a
   caller (eventually the CLI/web UI) should be able to say something more
   useful than a generic "not enough capacity" for the first case.
3. Filter further to nodes with enough free CPU *and* memory for the
   request's `ResourceRequirements`, *and* headroom under their own
   `max_vms` - a node can have free CPU/memory and still be excluded if
   it's already at its own VM-count cap.
4. Rank survivors by current load, least-loaded (`current_vm_count`)
   first - "spread", not bin-pack. Simpler than a bin-packing heuristic and
   naturally balances the fleet without needing separate tuning; bin-
   packing is a real, later design choice if density ever becomes the
   priority over spread. Ties break on the node's own id (as a string) -
   arbitrary, but deterministic, so placement (and its tests) never
   depends on incoming list order.
5. Take the top `replica_count`. If fewer than that many nodes survived
   step 3, the whole request fails with `InsufficientCapacity(requested,
   available)` - **no partial placement**. A caller that gets exactly what
   it asked for or a typed reason it didn't is easier to build on than one
   that also has to check whether it got fewer nodes than requested; if a
   product decision later wants partial placement, that's a deliberate,
   visible choice for the caller to make (e.g. retry with a smaller
   `replica_count`), not something this function does silently.

`SpecificRegions` is a **hard** filter, not "prefer this region, fall back
elsewhere" - the task brief's own algorithm description says to filter to
matching nodes, and a soft preference-with-fallback mode is a separate,
real product decision (should a deploy silently land somewhere the operator
didn't ask for?) that this task doesn't assume an answer to. A caller that
wants fallback behavior can retry with `AnyRegion` itself after a region-
specific failure - keeping that decision visible at the call site rather
than hidden inside `place`.

## Why an actor, not just the pure function directly

Two concurrent deploys must never both be told the same slice of capacity
is free and both land on a node that only has room for one - the task
brief calls this out explicitly as something to solve, not leave implicit.
`scheduling.gleam`'s actor solves it via OTP's own mailbox serialization:
`request_placement` is a `process.call`, so a second caller's message is
only processed after the first's has fully finished - including the
reservation. A successful placement immediately decrements the chosen
nodes' `available_cpu_millicores`/`available_memory_mb` and increments
`current_vm_count` in the actor's own state before replying, so by the
time the next request runs, the capacity it just took is already gone from
the view.

This is a **reservation**, not a **confirmation** - the actor has no idea
whether a caller's actual microVM provisioning afterward succeeds. A caller
whose provisioning fails after a successful placement should call
`release_capacity` to give the reservation back; short of that, the
actor's view will drift from reality until the next explicit
`set_node_capacity` resync for that node.

## What populates the capacity view (the deliberately open integration seam)

Nothing does yet, and that's intentional rather than an oversight. Today's
`Node` record (`persistence/nodes.gleam`) only carries *static* capacity
(`cpu_millicores`/`memory_mb` as declared at registration) - nothing yet
tracks *current* load. Getting real current-load data needs one of two
things that don't exist yet:

- **Per-node metrics collection** (a separate, currently-Backlog task) -
  the node agent would need to report live VM counts/resource usage back
  to the control plane.
- **`Instance` persistence** - `docs/data-model.md` §2.8's `instances`
  table already exists in the database (created by the initial migration),
  but nothing queries it yet; no `persistence/instances.gleam` exists. Even
  with that, "what's `max_vms` for a node" is a capacity-policy decision
  nothing has made yet (some function of `cpu_millicores`/`memory_mb`? A
  flat number? Configurable per node?) - guessing it here risks locking in
  the wrong policy before whoever builds the cold-deploy flow or per-node
  metrics has a real answer.

Rather than block on either, `scheduling.gleam`'s actor starts with an
**empty** capacity view and exposes `set_node_capacity`/`remove_node` as
the seam: whichever of the above lands first (or the cold-deploy-flow task
in the meantime, with its own placeholder policy) calls those to keep the
view current. The `place(...)` API and `PlacementDecision`/`PlacementError`
types themselves don't change regardless of how that seam eventually gets
filled - which is the point, since both downstream tasks (cold deploy flow,
autoscaling) consume this same interface directly.

## Verification

`test/control_plane/scheduling/placement_test.gleam` - pure, fixture-driven,
no DB/actor/network - covers every category this task's own brief calls
out directly:

- **Single-region**: least-loaded-first selection; nodes excluded for
  insufficient CPU, insufficient memory, or being at `max_vms` despite
  having free CPU/memory.
- **Multi-region**: `AnyRegion` picks the globally least-loaded nodes
  regardless of which region they're in (not confined to whichever region
  happens to be listed first); `SpecificRegions` never selects a
  less-loaded node in a region that wasn't asked for, even when it would
  otherwise win on load.
- **Node exhaustion**: fewer eligible nodes than `replica_count` returns
  `InsufficientCapacity(requested, available)` - not a crash, not a
  partial placement.
- **Region affinity that can't be satisfied**: a requested region with
  *zero* nodes (as opposed to nodes that are merely full) returns the
  distinct `NoNodesInRequestedRegions`, including the all-regions-empty
  case under `AnyRegion`.
- **Deterministic tie-breaking**: two nodes with identical load, fed in
  both list orders, always resolve to the same chosen node - constructed
  with known, literal UUID orderings rather than relying on `uuid.v4()` to
  happen to land favorably.

`test/control_plane/scheduling_test.gleam` covers what wrapping the
algorithm in an actor adds, that the pure tests above can't: a successful
placement reserves capacity against a *subsequent* request,
`release_capacity` gives it back, `remove_node` excludes a node from
future decisions, and - the actual concurrency claim - eight processes
racing `request_placement` against a node with room for exactly three
never place more than three of them (spawned as real concurrent OS
processes via `process.spawn`, not simulated).

## Explicitly out of scope (not this task's)

- Populating the capacity view from real node/instance state (see above).
- Bin-packing / density-optimized placement (spread was chosen as the
  simpler, safer starting point - see "Algorithm" above).
- Soft region preference with fallback (`SpecificRegions` is a hard
  filter - see above).
- Autoscaling policy (deciding *when*/*how much* to scale) - a separate,
  later task that will call into this same `place(...)`/actor API for its
  own scale-out placement decisions, not duplicate it.
