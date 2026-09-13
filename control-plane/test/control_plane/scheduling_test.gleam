//// Tests for the scheduler *actor* - reservation, release, and the
//// actual concurrency guarantee `scheduling.gleam`'s own doc comment
//// promises (two simultaneous callers never both get told the same
//// slice of capacity is free). `scheduling/placement_test.gleam`
//// covers the pure decision algorithm exhaustively; this file only
//// tests what wrapping it in an actor adds.

import control_plane/persistence/ids.{type RegionId, NodeId, RegionId}
import control_plane/scheduling
import control_plane/scheduling/placement.{
  type NodeCapacity, type PlacementRequest, type ResourceRequirements, AnyRegion,
  InsufficientCapacity, NodeCapacity, PlacementRequest, ResourceRequirements,
}
import gleam/erlang/process
import gleam/list
import youid/uuid

pub fn a_successful_placement_reserves_capacity_against_future_requests_test() {
  let assert Ok(started) = scheduling.start()
  let scheduler = started.data
  let eu = region("scheduling-reserve-eu")
  scheduling.set_node_capacity(
    scheduler,
    node("scheduling-reserve-node", eu, max_vms: 1),
  )

  let assert Ok(_first) =
    scheduling.request_placement(scheduler, request(replicas: 1))

  // The only node's single slot is now reserved - a second request
  // must not see it as free too.
  assert scheduling.request_placement(scheduler, request(replicas: 1))
    == Error(InsufficientCapacity(requested: 1, available: 0))
}

pub fn releasing_a_reservation_makes_the_capacity_available_again_test() {
  let assert Ok(started) = scheduling.start()
  let scheduler = started.data
  let eu = region("scheduling-release-eu")
  scheduling.set_node_capacity(
    scheduler,
    node("scheduling-release-node", eu, max_vms: 1),
  )

  let assert Ok(decision) =
    scheduling.request_placement(scheduler, request(replicas: 1))
  scheduling.release_capacity(scheduler, decision, resources())

  // `release_capacity` is a cast (`process.send`), not a call - give
  // the actor's mailbox a moment to process it before relying on the
  // effect being visible.
  process.sleep(50)

  let assert Ok(_second) =
    scheduling.request_placement(scheduler, request(replicas: 1))
}

pub fn removing_a_node_excludes_it_from_future_placement_test() {
  let assert Ok(started) = scheduling.start()
  let scheduler = started.data
  let eu = region("scheduling-remove-eu")
  let target = node("scheduling-remove-node", eu, max_vms: 5)
  scheduling.set_node_capacity(scheduler, target)
  scheduling.remove_node(scheduler, target.node_id)
  process.sleep(50)

  assert scheduling.request_placement(scheduler, request(replicas: 1))
    == Error(placement.NoNodesInRequestedRegions([]))
}

/// The actual claim this module's own doc comment makes: concurrent
/// callers never both get placed onto the same already-full slot.
/// Eight processes race to place onto a node with room for exactly
/// three - if the actor's mailbox weren't serializing these, more than
/// three could plausibly all observe "capacity free" before any of
/// them reserved it.
pub fn concurrent_requests_never_oversubscribe_a_nodes_capacity_test() {
  let assert Ok(started) = scheduling.start()
  let scheduler = started.data
  let eu = region("scheduling-concurrent-eu")
  scheduling.set_node_capacity(
    scheduler,
    node("scheduling-concurrent-node", eu, max_vms: 3),
  )

  let results = process.new_subject()
  let worker_count = 8
  list.repeat(Nil, worker_count)
  |> list.each(fn(_) {
    process.spawn(fn() {
      process.send(
        results,
        scheduling.request_placement(scheduler, request(replicas: 1)),
      )
    })
  })

  let outcomes =
    list.repeat(Nil, worker_count)
    |> list.map(fn(_) {
      let assert Ok(outcome) = process.receive(results, 2000)
      outcome
    })

  let successes = list.filter(outcomes, fn(outcome) { outcome |> is_ok })
  assert list.length(successes) == 3
}

fn is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn request(replicas replica_count: Int) -> PlacementRequest {
  PlacementRequest(
    app_id: application_id("scheduling-test-app"),
    region_affinity: AnyRegion,
    resources: resources(),
    replica_count: replica_count,
  )
}

fn resources() -> ResourceRequirements {
  ResourceRequirements(cpu_millicores: 500, memory_mb: 512)
}

fn node(
  seed: String,
  region_id: RegionId,
  max_vms max_vms: Int,
) -> NodeCapacity {
  NodeCapacity(
    node_id: NodeId(deterministic_uuid(seed)),
    region_id: region_id,
    total_cpu_millicores: 4000,
    available_cpu_millicores: 4000,
    total_memory_mb: 8192,
    available_memory_mb: 8192,
    current_vm_count: 0,
    max_vms: max_vms,
  )
}

fn region(seed: String) -> RegionId {
  RegionId(deterministic_uuid(seed))
}

fn application_id(seed: String) -> ids.ApplicationId {
  ids.ApplicationId(deterministic_uuid(seed))
}

fn deterministic_uuid(seed: String) -> uuid.Uuid {
  let assert Ok(namespace) =
    uuid.from_string("00000000-0000-0000-0000-000000000000")
  let assert Ok(id) = uuid.v5(namespace, <<seed:utf8>>)
  id
}
