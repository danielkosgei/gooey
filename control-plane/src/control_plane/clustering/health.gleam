//// Turns the control plane's view of each node's connection into the
//// node's recorded health (`nodes.health_status`), which is what the
//// scheduler places by (`deploy.gleam` only uses `Healthy` nodes) and what
//// the edge proxies route by (`edge/routing.gleam`: an unreachable node's
//// instances are not sent traffic).
////
//// The rule is the plain one: a node whose distributed-Erlang connection is
//// up is `Healthy`; one that is down or backing off is `Unreachable`. Two
//// things are left alone: `Degraded` (an operator's "stop sending it new
//// work" - routing treats it as draining) and decommissioned nodes.
////
//// This is the *slow* signal: a node that dies is noticed when its
//// connection closes (immediately, if the host or process went away) or
//// when distribution's heartbeat gives up on a silent one (`net_ticktime`,
//// 60 s by default - a partition looks alive that long). The edges don't wait
//// for it: they see failures on the wire at once (docs/edge-failover.md).

import control_plane/clustering/manager
import control_plane/clustering/node_connector.{type ConnectionState}
import control_plane/persistence/ids.{type NodeId}
import control_plane/persistence/nodes.{type HealthStatus}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import pog

pub type Message {
  Tick
  /// Look now, and reply when done (for tests).
  CheckNow(reply_to: Subject(Nil))
}

pub type Deps {
  Deps(
    db_pool: process.Name(pog.Message),
    /// Each connected-or-not node's connection state.
    statuses: fn() -> List(#(NodeId, ConnectionState)),
    interval_ms: Int,
  )
}

/// The health a node should be recorded as, if it should change.
pub fn desired(
  recorded: HealthStatus,
  decommissioned: Bool,
  connection: ConnectionState,
) -> Option(HealthStatus) {
  case decommissioned, recorded, connection {
    // Not ours to change: being retired, or drained by an operator.
    True, _, _ -> None
    False, nodes.Degraded, _ -> None
    False, nodes.Unreachable, node_connector.Connected -> Some(nodes.Healthy)
    False, nodes.Healthy, node_connector.Connected -> None
    False, nodes.Healthy, _ -> Some(nodes.Unreachable)
    False, nodes.Unreachable, _ -> None
  }
}

pub fn start(deps: Deps) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send_after(self, deps.interval_ms, Tick)
    actor.initialised(#(self, deps, pog.named_connection(deps.db_pool)))
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

/// Supervised, reading connection states from the clustering manager.
pub fn supervised(
  db_pool: process.Name(pog.Message),
  manager_name: process.Name(manager.Message),
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() {
    start(Deps(
      db_pool:,
      statuses: fn() {
        manager.get_statuses(process.named_subject(manager_name))
        |> list.map(fn(entry) { #(entry.0, { entry.1 }.state) })
      },
      interval_ms: 1000,
    ))
  })
}

pub fn check_now(health: Subject(Message)) -> Nil {
  actor.call(health, waiting: 10_000, sending: CheckNow)
}

fn handle(
  state: #(Subject(Message), Deps, pog.Connection),
  message: Message,
) -> actor.Next(#(Subject(Message), Deps, pog.Connection), Message) {
  let #(self, deps, db) = state
  case message {
    Tick -> {
      sync(deps, db)
      process.send_after(self, deps.interval_ms, Tick)
      actor.continue(state)
    }
    CheckNow(reply_to) -> {
      sync(deps, db)
      process.send(reply_to, Nil)
      actor.continue(state)
    }
  }
}

/// Brings each node's recorded health in line with its connection. A
/// database that can't be read changes nothing.
fn sync(deps: Deps, db: pog.Connection) -> Nil {
  case nodes.list_all(db) {
    Error(_) -> Nil
    Ok(all) -> {
      let connections: Dict(NodeId, ConnectionState) =
        dict.from_list(deps.statuses())
      list.each(all, fn(node) {
        case dict.get(connections, node.id) {
          // No connector for it (yet): nothing known.
          Error(Nil) -> Nil
          Ok(connection) ->
            case
              desired(
                node.health_status,
                option.is_some(node.decommissioned_at),
                connection,
              )
            {
              Some(health) -> {
                let _ = nodes.update_health(db, node.id, health)
                Nil
              }
              None -> Nil
            }
        }
      })
    }
  }
}
