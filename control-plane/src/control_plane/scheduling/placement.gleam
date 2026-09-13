//// The deploy scheduler's core decision: given a placement request and
//// the fleet's current capacity, which node(s) should host it. A pure
//// function (`place`) with no I/O - see `control_plane/scheduling.gleam`
//// for the stateful actor that wraps it with an actual, live capacity
//// view and serializes concurrent requests through it.
////
//// Deliberately decoupled from `docs/data-model.md`'s `Placement`/
//// `Instance` entities (already-existing DB tables, no Gleam
//// persistence layer yet): those track *desired* and *actual* deploy
//// state over time, durably. `NodeCapacity` here is a much narrower,
//// disposable snapshot of "how much room is left on this node right
//// now" - exactly enough for this module's own job (pick nodes for one
//// request) and nothing about deploy lifecycle. Wiring a
//// `NodeCapacity` view from real node/instance state (today, `Node`
//// only records *static* `cpu_millicores`/`memory_mb`, not current
//// load - live per-node metrics collection is explicitly a separate,
//// not-yet-built task) is out of scope here; see
//// `control_plane/scheduling.gleam`'s own doc comment for the actual
//// integration seam this leaves for that later work.

import control_plane/persistence/ids.{
  type ApplicationId, type NodeId, type RegionId,
}
import gleam/int
import gleam/list
import gleam/order
import gleam/string

pub type NodeCapacity {
  NodeCapacity(
    node_id: NodeId,
    region_id: RegionId,
    total_cpu_millicores: Int,
    available_cpu_millicores: Int,
    total_memory_mb: Int,
    available_memory_mb: Int,
    current_vm_count: Int,
    max_vms: Int,
  )
}

pub type ResourceRequirements {
  ResourceRequirements(cpu_millicores: Int, memory_mb: Int)
}

/// `AnyRegion`: no preference, every region's nodes are eligible.
/// `SpecificRegions`: a *hard* constraint, not a soft preference with
/// fallback - the task brief's own algorithm description says to
/// filter down to matching nodes, not to prefer-then-fall-back. A soft
/// "prefer eu-west, but anywhere is fine" mode is a real, separate
/// product decision (the brief explicitly calls this kind of ambiguity
/// out as something to confirm rather than assume) - if a caller wants
/// that behavior today, it can retry with `AnyRegion` itself after a
/// `NoNodesInRequestedRegions`/`InsufficientCapacity` error, which
/// keeps the fallback decision visible at the call site instead of
/// silently happening inside `place`.
pub type RegionAffinity {
  AnyRegion
  SpecificRegions(List(RegionId))
}

pub type PlacementRequest {
  PlacementRequest(
    app_id: ApplicationId,
    region_affinity: RegionAffinity,
    resources: ResourceRequirements,
    replica_count: Int,
  )
}

pub type NodePlacement {
  NodePlacement(node_id: NodeId, region_id: RegionId)
}

pub type PlacementDecision {
  PlacementDecision(placements: List(NodePlacement))
}

pub type PlacementError {
  /// `replica_count` itself is nonsensical (<= 0) - checked first, so a
  /// caller passing a bad request gets a specific error rather than an
  /// `InsufficientCapacity(0, _)` that reads like a fleet problem.
  InvalidReplicaCount(replica_count: Int)
  /// The requested region(s) have *no* nodes at all, regardless of
  /// capacity - `AnyRegion` against a completely empty fleet reports
  /// this too, with an empty `regions` list. Deliberately distinct from
  /// `InsufficientCapacity`: this is a topology/config problem (wrong
  /// region name, a region that was never provisioned) the caller
  /// should surface differently from "the fleet is just busy right
  /// now" - the task brief calls this distinction out explicitly.
  NoNodesInRequestedRegions(regions: List(RegionId))
  /// Eligible nodes exist (region-wise), but fewer than
  /// `replica_count` of them have enough free capacity for the
  /// workload. No partial placement - the task brief flags "partial
  /// vs. hard failure vs. retry" as a product decision to confirm
  /// rather than assume, and a caller that gets exactly the nodes it
  /// asked for or a typed error to react to is easier to reason about
  /// than one that also has to check whether it got fewer than it
  /// asked for.
  InsufficientCapacity(requested: Int, available: Int)
}

/// Picks `request.replica_count` nodes for `request` out of `nodes`,
/// or reports why it can't. Pure and total - no network/DB/actor calls,
/// so it's exhaustively unit-testable against fixture data alone (see
/// `test/control_plane/scheduling/placement_test.gleam`).
///
/// Algorithm, in order:
///
///   1. Filter to nodes matching `region_affinity`.
///   2. Filter further to nodes with enough free CPU/memory *and*
///      headroom under `max_vms`.
///   3. Rank survivors by current load, least-loaded first ("spread",
///      not bin-pack - simpler and safer to start with, per the task
///      brief's own reasoning: it naturally balances load across the
///      fleet without needing a bin-packing heuristic tuned later).
///      Ties (identical `current_vm_count`) break on `node_id`'s own
///      string form - arbitrary, but deterministic, so tests never
///      flake on map/list ordering.
///   4. Take the top `replica_count`.
pub fn place(
  request: PlacementRequest,
  nodes: List(NodeCapacity),
) -> Result(PlacementDecision, PlacementError) {
  case request.replica_count <= 0 {
    True -> Error(InvalidReplicaCount(request.replica_count))
    False -> place_valid_request(request, nodes)
  }
}

fn place_valid_request(
  request: PlacementRequest,
  nodes: List(NodeCapacity),
) -> Result(PlacementDecision, PlacementError) {
  let in_region = list.filter(nodes, matches_region(_, request.region_affinity))
  case in_region {
    [] ->
      Error(
        NoNodesInRequestedRegions(requested_regions(request.region_affinity)),
      )
    _ -> {
      let eligible = list.filter(in_region, has_capacity(_, request.resources))
      let available = list.length(eligible)
      case available >= request.replica_count {
        False -> Error(InsufficientCapacity(request.replica_count, available))
        True ->
          eligible
          |> rank_by_load
          |> list.take(request.replica_count)
          |> list.map(to_node_placement)
          |> PlacementDecision
          |> Ok
      }
    }
  }
}

fn requested_regions(affinity: RegionAffinity) -> List(RegionId) {
  case affinity {
    AnyRegion -> []
    SpecificRegions(regions) -> regions
  }
}

fn matches_region(node: NodeCapacity, affinity: RegionAffinity) -> Bool {
  case affinity {
    AnyRegion -> True
    SpecificRegions(regions) -> list.contains(regions, node.region_id)
  }
}

fn has_capacity(node: NodeCapacity, resources: ResourceRequirements) -> Bool {
  node.available_cpu_millicores >= resources.cpu_millicores
  && node.available_memory_mb >= resources.memory_mb
  && node.current_vm_count < node.max_vms
}

fn rank_by_load(nodes: List(NodeCapacity)) -> List(NodeCapacity) {
  list.sort(nodes, by: compare_load)
}

fn compare_load(a: NodeCapacity, b: NodeCapacity) -> order.Order {
  case int.compare(a.current_vm_count, b.current_vm_count) {
    order.Eq ->
      string.compare(
        ids.node_id_to_string(a.node_id),
        ids.node_id_to_string(b.node_id),
      )
    other -> other
  }
}

fn to_node_placement(node: NodeCapacity) -> NodePlacement {
  NodePlacement(node_id: node.node_id, region_id: node.region_id)
}
