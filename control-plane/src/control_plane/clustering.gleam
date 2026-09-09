//// Distributed-Erlang connectivity between the control plane and
//// registered data-plane nodes: connect, authenticate via per-node
//// cookie, monitor, and reconnect with jittered backoff on
//// disconnect/failure.
////
//// See docs/clustering.md for the design and its deliberately deferred
//// concerns (TLS distribution, cross-node mesh visibility, cookie
//// rotation). The CRDT-backed shared state / global process registry
//// that a later task builds sits on top of the connectivity this module
//// provides - it isn't part of this module.

import control_plane/clustering/manager
import control_plane/clustering/node_connector.{type Message as ConnectorMessage}
import control_plane/persistence/nodes.{type Node as PersistedNode}
import gleam/erlang/process.{type Subject}
import gleam/otp/factory_supervisor as factory
import gleam/otp/static_supervisor.{type Supervisor} as supervisor
import gleam/otp/supervision.{type ChildSpecification}
import pog

type NodeFactory =
  factory.Supervisor(PersistedNode, Subject(ConnectorMessage))

/// Process names this subsystem needs, created once at startup with
/// `process.new_name` (see `gooey.main`) and threaded through - never
/// regenerated, per that function's own warning against dynamic atom
/// creation.
pub type Names {
  Names(
    db_pool: process.Name(pog.Message),
    node_factory: process.Name(
      factory.Message(PersistedNode, Subject(ConnectorMessage)),
    ),
    manager: process.Name(manager.Message),
  )
}

/// A `ChildSpecification` for the top-level supervisor to supervise this
/// subsystem. Internally a small `one_for_one` supervisor of its own: the
/// node factory (which owns the actual per-node connections) and the
/// manager (which starts/stops connectors from persistence) as siblings,
/// factory first so it's already up by the time the manager's first
/// reconcile runs.
pub fn supervised(names: Names) -> ChildSpecification(Supervisor) {
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(node_factory_child(names))
  |> supervisor.add(manager_child(names))
  |> supervisor.supervised
}

fn node_factory_child(names: Names) -> ChildSpecification(NodeFactory) {
  factory.worker_child(fn(node: PersistedNode) {
    node_connector.start(
      node,
      node_connector.default_backoff,
      node_connector.real_connect,
    )
  })
  |> factory.named(names.node_factory)
  |> factory.supervised
}

fn manager_child(names: Names) -> ChildSpecification(Subject(manager.Message)) {
  supervision.worker(fn() {
    manager.start(names.db_pool, names.node_factory, names.manager)
  })
}
