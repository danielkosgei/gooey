//// The deploy scheduler: an actor that owns a live view of the
//// fleet's per-node capacity and serializes placement decisions
//// through it. `control_plane/scheduling/placement.gleam` has the
//// actual decision algorithm (`place`), pure and independently unit-
//// tested; this module is the thin stateful shell around it that a
//// real deploy flow calls into.
////
//// **Populating the capacity view is the integration seam this task
//// deliberately leaves open, not an oversight.** Today `Node` (see
//// `persistence/nodes.gleam`) only records *static* capacity
//// (`cpu_millicores`/`memory_mb`) - nothing yet tracks *current* load
//// (how many VMs are actually running where), because that needs
//// either the not-yet-built per-node metrics collection task or the
//// not-yet-built `Instance` persistence layer (`docs/data-model.md`
//// §2.8's table already exists in the DB; nothing queries it yet).
//// Rather than block on either, this actor starts with an empty
//// capacity view and exposes `set_node_capacity`/`remove_node` for
//// whichever of those lands first to call - or for the cold-deploy-
//// flow task to poll `nodes.list_all` and report a `max_vms`/
//// `current_vm_count` policy of its own choosing in the meantime.
////
//// **Double-booking**: `request_placement` is a `process.call` into
//// this actor, so two concurrent callers are naturally serialized by
//// the actor's own mailbox - the second call's `place` only ever runs
//// after the first's reservation has already been applied to
//// `capacity`. A successful placement immediately reserves its
//// resources (decrements available CPU/memory, increments
//// `current_vm_count`) against this actor's *own* view before
//// replying, so the next request never sees stale, already-spoken-for
//// capacity. This is a reservation, not a confirmation - nothing here
//// knows whether the deploy flow's actual provisioning subsequently
//// succeeds or fails; a caller whose provisioning fails after a
//// successful placement should call `release_capacity` to undo the
//// reservation, or the fleet's view drifts stale until the next
//// `set_node_capacity` resync.

import control_plane/persistence/ids.{type NodeId}
import control_plane/scheduling/placement.{
  type NodeCapacity, type PlacementDecision, type PlacementError,
  type PlacementRequest, NodeCapacity,
}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}

pub type Message {
  RequestPlacement(
    request: PlacementRequest,
    reply_to: Subject(Result(PlacementDecision, PlacementError)),
  )
  SetNodeCapacity(capacity: NodeCapacity)
  RemoveNode(node_id: NodeId)
  ReleaseCapacity(
    decision: PlacementDecision,
    resources: placement.ResourceRequirements,
  )
}

type State {
  State(capacity: Dict(NodeId, NodeCapacity))
}

/// A `ChildSpecification` for the top-level supervisor to supervise this
/// subsystem's actor.
pub fn supervised() -> ChildSpecification(Subject(Message)) {
  supervision.worker(start)
}

/// Starts the scheduler actor directly, outside the supervision tree -
/// what `scheduling_test.gleam` uses, matching
/// `clustering/node_connector.gleam`'s own exported `start` for the
/// same reason (a test needs a `Subject` to talk to, without pulling in
/// the whole app's supervisor).
pub fn start() -> actor.StartResult(Subject(Message)) {
  actor.new(State(capacity: dict.new()))
  |> actor.on_message(handle_message)
  |> actor.start
}

/// Asks the scheduler to place `request`, waiting for its decision.
/// A successful decision is already reserved against the scheduler's
/// own capacity view by the time this returns - see this module's own
/// doc comment on why that matters for concurrent callers.
pub fn request_placement(
  scheduler: Subject(Message),
  request: PlacementRequest,
) -> Result(PlacementDecision, PlacementError) {
  process.call(scheduler, 5000, RequestPlacement(request, _))
}

/// Registers or refreshes one node's capacity - the only way capacity
/// enters this actor (see this module's own doc comment on why nothing
/// here polls the database itself yet).
pub fn set_node_capacity(
  scheduler: Subject(Message),
  capacity: NodeCapacity,
) -> Nil {
  process.send(scheduler, SetNodeCapacity(capacity))
}

/// Drops a node from the capacity view entirely - decommissioned,
/// unreachable, or never registered with `set_node_capacity` in the
/// first place (a no-op either way).
pub fn remove_node(scheduler: Subject(Message), node_id: NodeId) -> Nil {
  process.send(scheduler, RemoveNode(node_id))
}

/// Undoes a reservation `request_placement` made, for a caller whose
/// actual provisioning subsequently failed - see this module's own doc
/// comment. `resources` must be the same `ResourceRequirements` the
/// original request carried; this module has no other record of it
/// once `request_placement` has returned.
pub fn release_capacity(
  scheduler: Subject(Message),
  decision: PlacementDecision,
  resources: placement.ResourceRequirements,
) -> Nil {
  process.send(scheduler, ReleaseCapacity(decision, resources))
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    RequestPlacement(request, reply_to) -> {
      let nodes = dict.values(state.capacity)
      let result = placement.place(request, nodes)
      let new_capacity = case result {
        Ok(decision) -> reserve(state.capacity, decision, request.resources)
        Error(_) -> state.capacity
      }
      process.send(reply_to, result)
      actor.continue(State(capacity: new_capacity))
    }

    SetNodeCapacity(capacity) ->
      actor.continue(
        State(capacity: dict.insert(state.capacity, capacity.node_id, capacity)),
      )

    RemoveNode(node_id) ->
      actor.continue(State(capacity: dict.delete(state.capacity, node_id)))

    ReleaseCapacity(decision, resources) ->
      actor.continue(
        State(capacity: release(state.capacity, decision, resources)),
      )
  }
}

fn reserve(
  capacity: Dict(NodeId, NodeCapacity),
  decision: PlacementDecision,
  resources: placement.ResourceRequirements,
) -> Dict(NodeId, NodeCapacity) {
  list.fold(decision.placements, capacity, fn(acc, chosen) {
    adjust(acc, chosen.node_id, fn(node) {
      NodeCapacity(
        ..node,
        available_cpu_millicores: node.available_cpu_millicores
          - resources.cpu_millicores,
        available_memory_mb: node.available_memory_mb - resources.memory_mb,
        current_vm_count: node.current_vm_count + 1,
      )
    })
  })
}

fn release(
  capacity: Dict(NodeId, NodeCapacity),
  decision: PlacementDecision,
  resources: placement.ResourceRequirements,
) -> Dict(NodeId, NodeCapacity) {
  list.fold(decision.placements, capacity, fn(acc, chosen) {
    adjust(acc, chosen.node_id, fn(node) {
      NodeCapacity(
        ..node,
        available_cpu_millicores: node.available_cpu_millicores
          + resources.cpu_millicores,
        available_memory_mb: node.available_memory_mb + resources.memory_mb,
        current_vm_count: node.current_vm_count - 1,
      )
    })
  })
}

/// Applies `update` to the node at `node_id`, if it's still in the
/// map - a reservation/release against a node that's since been
/// `remove_node`d (decommissioned mid-flight) is a no-op rather than a
/// crash, since there's nothing left to adjust.
fn adjust(
  capacity: Dict(NodeId, NodeCapacity),
  node_id: NodeId,
  update: fn(NodeCapacity) -> NodeCapacity,
) -> Dict(NodeId, NodeCapacity) {
  case dict.get(capacity, node_id) {
    Ok(node) -> dict.insert(capacity, node_id, update(node))
    Error(Nil) -> capacity
  }
}
