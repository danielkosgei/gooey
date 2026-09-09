//// Owns the mapping from registered node -> connector process, and
//// reconciles it against persistence: starts a `node_connector` for any
//// node that doesn't have one yet, and shuts down connectors for nodes
//// that have disappeared (decommissioned/deleted) since the last
//// reconcile. Also answers status queries for the health-check/
//// observability tasks that will build on this.
////
//// Reconciling from persistence on every run (rather than trusting
//// in-memory state) is what makes a control-plane restart safe: a fresh
//// manager has an empty `connectors` dict and rebuilds it from whatever
//// is actually in the database, per docs/clustering.md.

import control_plane/clustering/node_connector.{type Status}
import control_plane/persistence/ids.{type NodeId}
import control_plane/persistence/nodes.{type Node as PersistedNode}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import pog

pub type Message {
  Reconcile
  GetStatus(node_id: NodeId, reply_to: Subject(Result(Status, Nil)))
  GetStatuses(reply_to: Subject(List(#(NodeId, Status))))
}

type ConnectorSubject =
  Subject(node_connector.Message)

type Factory =
  factory.Supervisor(PersistedNode, ConnectorSubject)

type State {
  State(
    self: Subject(Message),
    db: pog.Connection,
    factory: Factory,
    connectors: Dict(NodeId, ConnectorSubject),
  )
}

pub fn start(
  db_pool_name: process.Name(pog.Message),
  node_factory_name: process.Name(
    factory.Message(PersistedNode, ConnectorSubject),
  ),
  manager_name: process.Name(Message),
) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    let db_conn = pog.named_connection(db_pool_name)
    let node_factory = factory.get_by_name(node_factory_name)

    process.send(self, Reconcile)

    Ok(
      actor.initialised(State(
        self:,
        db: db_conn,
        factory: node_factory,
        connectors: dict.new(),
      ))
      |> actor.selecting(process.new_selector() |> process.select(self))
      |> actor.returning(self),
    )
  })
  |> actor.on_message(handle_message)
  |> actor.named(manager_name)
  |> actor.start
}

/// Ask the manager to re-derive its connector set from persistence right
/// now, instead of waiting for the next scheduled reconcile. Intended for
/// a future "register/remove node" API to call after writing to
/// persistence.
pub fn reconcile_now(manager: Subject(Message)) -> Nil {
  process.send(manager, Reconcile)
}

pub fn get_status(
  manager: Subject(Message),
  node_id: NodeId,
) -> Result(Status, Nil) {
  actor.call(manager, waiting: 5000, sending: GetStatus(node_id, _))
}

pub fn get_statuses(manager: Subject(Message)) -> List(#(NodeId, Status)) {
  actor.call(manager, waiting: 5000, sending: GetStatuses)
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Reconcile -> reconcile(state)
    GetStatus(node_id, reply_to) -> {
      let result = case dict.get(state.connectors, node_id) {
        Ok(subject) -> Ok(node_connector.get_status(subject, 5000))
        Error(_) -> Error(Nil)
      }
      process.send(reply_to, result)
      actor.continue(state)
    }
    GetStatuses(reply_to) -> {
      let statuses =
        state.connectors
        |> dict.to_list
        |> list.map(fn(pair) {
          let #(node_id, subject) = pair
          #(node_id, node_connector.get_status(subject, 5000))
        })
      process.send(reply_to, statuses)
      actor.continue(state)
    }
  }
}

fn reconcile(state: State) -> actor.Next(State, Message) {
  case nodes.list_all(state.db) {
    Ok(node_rows) ->
      actor.continue(
        State(..state, connectors: reconcile_connectors(state, node_rows)),
      )
    Error(_) -> {
      // The DB pool may not have connected yet (e.g. cold boot racing
      // pog's async connect) - retry shortly rather than crashing the
      // supervisor over a startup race.
      process.send_after(state.self, 2000, Reconcile)
      actor.continue(state)
    }
  }
}

fn reconcile_connectors(
  state: State,
  node_rows: List(PersistedNode),
) -> Dict(NodeId, ConnectorSubject) {
  let current_ids = list.map(node_rows, fn(node) { node.id })

  let with_additions =
    list.fold(node_rows, state.connectors, fn(acc, node_row) {
      case dict.has_key(acc, node_row.id) {
        True -> acc
        False ->
          case factory.start_child(state.factory, node_row) {
            Ok(started) -> dict.insert(acc, node_row.id, started.data)
            // Logging this is the observability task's job; keep
            // reconciling the rest of the fleet either way.
            Error(_) -> acc
          }
      }
    })

  let stale_ids =
    with_additions
    |> dict.keys
    |> list.filter(fn(id) { !list.contains(current_ids, id) })

  list.each(stale_ids, fn(id) {
    case dict.get(with_additions, id) {
      Ok(subject) -> process.send(subject, node_connector.Shutdown)
      Error(_) -> Nil
    }
  })

  list.fold(stale_ids, with_additions, fn(acc, id) { dict.delete(acc, id) })
}
