//// Exhaustive unit tests for `scheduling/placement.place` - pure and
//// fixture-driven, no actor/DB/network involved (that's
//// `scheduling_test.gleam`'s job, for the stateful wrapper). Covers
//// this task's own acceptance criteria directly: single-region,
//// multi-region, node exhaustion, an unsatisfiable region affinity,
//// and deterministic tie-breaking.

import control_plane/persistence/ids.{type RegionId, NodeId, RegionId}
import control_plane/scheduling/placement.{
  type NodeCapacity, type PlacementRequest, AnyRegion, InsufficientCapacity,
  InvalidReplicaCount, NoNodesInRequestedRegions, NodeCapacity, NodePlacement,
  PlacementDecision, PlacementRequest, ResourceRequirements, SpecificRegions,
}
import gleam/list
import youid/uuid

const app_id_seed = "10000000-0000-0000-0000-000000000000"

const eu_region_seed = "20000000-0000-0000-0000-0000000000e1"

const us_region_seed = "20000000-0000-0000-0000-0000000000a1"

pub fn single_region_selects_the_two_least_loaded_nodes_test() {
  let eu = region(eu_region_seed)
  let busy = node("n-busy", eu, vm_count: 5, max_vms: 10)
  let idle = node("n-idle", eu, vm_count: 0, max_vms: 10)
  let medium = node("n-medium", eu, vm_count: 2, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 2), [busy, idle, medium])

  assert decision
    == PlacementDecision([
      NodePlacement(idle.node_id, eu),
      NodePlacement(medium.node_id, eu),
    ])
}

pub fn single_region_excludes_nodes_without_enough_free_cpu_test() {
  let eu = region(eu_region_seed)
  let tight_cpu =
    NodeCapacity(
      ..node("n-tight-cpu", eu, vm_count: 0, max_vms: 10),
      available_cpu_millicores: 100,
    )
  let roomy = node("n-roomy", eu, vm_count: 1, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 1), [tight_cpu, roomy])

  assert decision == PlacementDecision([NodePlacement(roomy.node_id, eu)])
}

pub fn single_region_excludes_nodes_without_enough_free_memory_test() {
  let eu = region(eu_region_seed)
  let tight_memory =
    NodeCapacity(
      ..node("n-tight-mem", eu, vm_count: 0, max_vms: 10),
      available_memory_mb: 64,
    )
  let roomy = node("n-roomy", eu, vm_count: 1, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 1), [tight_memory, roomy])

  assert decision == PlacementDecision([NodePlacement(roomy.node_id, eu)])
}

pub fn a_node_at_its_max_vms_is_excluded_even_with_free_resources_test() {
  let eu = region(eu_region_seed)
  let full = node("n-full", eu, vm_count: 3, max_vms: 3)
  let open = node("n-open", eu, vm_count: 5, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 1), [full, open])

  assert decision == PlacementDecision([NodePlacement(open.node_id, eu)])
}

pub fn multi_region_any_affinity_picks_the_least_loaded_nodes_regardless_of_region_test() {
  let eu = region(eu_region_seed)
  let us = region(us_region_seed)
  let eu_idle = node("n-eu-idle", eu, vm_count: 0, max_vms: 10)
  let eu_busy = node("n-eu-busy", eu, vm_count: 9, max_vms: 10)
  let us_idle = node("n-us-idle", us, vm_count: 1, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 2), [
      eu_idle,
      eu_busy,
      us_idle,
    ])

  // The two least-loaded nodes span both regions - `AnyRegion` never
  // artificially confines itself to one.
  assert decision
    == PlacementDecision([
      NodePlacement(eu_idle.node_id, eu),
      NodePlacement(us_idle.node_id, us),
    ])
}

pub fn specific_region_affinity_never_selects_a_less_loaded_node_in_another_region_test() {
  let eu = region(eu_region_seed)
  let us = region(us_region_seed)
  let eu_busy = node("n-eu-busy", eu, vm_count: 8, max_vms: 10)
  let us_idle = node("n-us-idle", us, vm_count: 0, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(SpecificRegions([eu]), replicas: 1), [
      eu_busy,
      us_idle,
    ])

  assert decision == PlacementDecision([NodePlacement(eu_busy.node_id, eu)])
}

pub fn node_exhaustion_reports_insufficient_capacity_not_a_partial_placement_test() {
  let eu = region(eu_region_seed)
  let only_one = node("n-only-one", eu, vm_count: 0, max_vms: 10)

  let result = placement.place(request(AnyRegion, replicas: 3), [only_one])

  assert result == Error(InsufficientCapacity(requested: 3, available: 1))
}

pub fn a_pool_where_no_node_has_capacity_at_all_is_also_insufficient_capacity_test() {
  let eu = region(eu_region_seed)
  let full_a = node("n-full-a", eu, vm_count: 10, max_vms: 10)
  let full_b = node("n-full-b", eu, vm_count: 10, max_vms: 10)

  let result =
    placement.place(request(AnyRegion, replicas: 1), [full_a, full_b])

  assert result == Error(InsufficientCapacity(requested: 1, available: 0))
}

pub fn a_region_with_zero_nodes_is_a_distinct_error_from_insufficient_capacity_test() {
  let eu = region(eu_region_seed)
  let us = region(us_region_seed)
  let eu_node = node("n-eu", eu, vm_count: 0, max_vms: 10)

  // Plenty of *fleet-wide* capacity - just none of it in the requested
  // region. This must not be reported the same way as "the region has
  // nodes, they're just full."
  let result =
    placement.place(request(SpecificRegions([us]), replicas: 1), [eu_node])

  assert result == Error(NoNodesInRequestedRegions([us]))
}

pub fn an_empty_fleet_with_any_affinity_reports_no_nodes_with_an_empty_region_list_test() {
  let result = placement.place(request(AnyRegion, replicas: 1), [])

  assert result == Error(NoNodesInRequestedRegions([]))
}

pub fn a_nonpositive_replica_count_is_rejected_before_looking_at_nodes_test() {
  let eu = region(eu_region_seed)
  let plenty = node("n-plenty", eu, vm_count: 0, max_vms: 10)

  assert placement.place(request(AnyRegion, replicas: 0), [plenty])
    == Error(InvalidReplicaCount(0))
  assert placement.place(request(AnyRegion, replicas: -1), [plenty])
    == Error(InvalidReplicaCount(-1))
}

/// Two nodes with identical load must break the tie the same way every
/// time - on `node_id`'s own string form - or this test (and any real
/// placement) would flake/vary across runs depending on incoming list
/// order. Constructs UUIDs with known string ordering directly rather
/// than relying on `uuid.v4()`'s randomness to land favorably.
pub fn tie_breaking_between_equally_loaded_nodes_is_deterministic_test() {
  let eu = region(eu_region_seed)
  let assert Ok(lower_id) =
    uuid.from_string("00000000-0000-0000-0000-000000000001")
  let assert Ok(higher_id) =
    uuid.from_string("00000000-0000-0000-0000-000000000002")
  let lower =
    NodeCapacity(
      ..node("_", eu, vm_count: 4, max_vms: 10),
      node_id: NodeId(lower_id),
    )
  let higher =
    NodeCapacity(
      ..node("_", eu, vm_count: 4, max_vms: 10),
      node_id: NodeId(higher_id),
    )

  // Feed them in both orders - the result must be identical either way.
  let assert Ok(decision_a) =
    placement.place(request(AnyRegion, replicas: 1), [higher, lower])
  let assert Ok(decision_b) =
    placement.place(request(AnyRegion, replicas: 1), [lower, higher])

  assert decision_a
    == PlacementDecision([NodePlacement(lower_id |> NodeId, eu)])
  assert decision_a == decision_b
}

pub fn a_full_replica_count_is_placed_across_more_than_two_regions_test() {
  let eu = region(eu_region_seed)
  let us = region(us_region_seed)
  let ap = region("20000000-0000-0000-0000-0000000000a9")
  let eu_node = node("n-eu", eu, vm_count: 0, max_vms: 10)
  let us_node = node("n-us", us, vm_count: 0, max_vms: 10)
  let ap_node = node("n-ap", ap, vm_count: 0, max_vms: 10)

  let assert Ok(decision) =
    placement.place(request(AnyRegion, replicas: 3), [eu_node, us_node, ap_node])

  let regions_used = list.map(decision.placements, fn(p) { p.region_id })
  assert list.contains(regions_used, eu)
  assert list.contains(regions_used, us)
  assert list.contains(regions_used, ap)
}

fn request(
  affinity: placement.RegionAffinity,
  replicas replica_count: Int,
) -> PlacementRequest {
  PlacementRequest(
    app_id: application_id(app_id_seed),
    region_affinity: affinity,
    resources: ResourceRequirements(cpu_millicores: 500, memory_mb: 512),
    replica_count: replica_count,
  )
}

fn node(
  seed: String,
  region_id: RegionId,
  vm_count vm_count: Int,
  max_vms max_vms: Int,
) -> NodeCapacity {
  NodeCapacity(
    node_id: NodeId(deterministic_uuid(seed)),
    region_id: region_id,
    total_cpu_millicores: 4000,
    available_cpu_millicores: 4000,
    total_memory_mb: 8192,
    available_memory_mb: 8192,
    current_vm_count: vm_count,
    max_vms: max_vms,
  )
}

fn region(seed: String) -> RegionId {
  let assert Ok(id) = uuid.from_string(seed)
  RegionId(id)
}

fn application_id(seed: String) -> ids.ApplicationId {
  let assert Ok(id) = uuid.from_string(seed)
  ids.ApplicationId(id)
}

/// Every distinct `seed` string used across a test file must map to a
/// distinct, stable uuid - `uuid.v5` (name-based, deterministic) over
/// a fixed namespace does exactly that without this file needing to
/// hand-write a valid UUID literal for every single fixture node.
fn deterministic_uuid(seed: String) -> uuid.Uuid {
  let assert Ok(namespace) =
    uuid.from_string("00000000-0000-0000-0000-000000000000")
  let assert Ok(id) = uuid.v5(namespace, <<seed:utf8>>)
  id
}
