//// Node health, recorded from each node's connection: the decision table
//// (pure), and the actor that applies it against a real database.

import control_plane/clustering/health
import control_plane/clustering/node_connector.{
  type ConnectionState, Backoff, Connected, Connecting, Disconnected,
}
import control_plane/persistence/db
import control_plane/persistence/ids.{type NodeId}
import control_plane/persistence/nodes.{Degraded, Healthy, Unreachable}
import control_plane/persistence/regions
import gleam/erlang/process
import gleam/int
import gleam/option.{None, Some}
import pog

// ----------------------------------------------------------- the decision

pub fn a_connected_node_is_healthy_and_a_disconnected_one_unreachable_test() {
  // New nodes start unreachable: connecting is what makes them healthy.
  assert health.desired(Unreachable, False, Connected) == Some(Healthy)
  assert health.desired(Healthy, False, Connected) == None
  assert health.desired(Healthy, False, Backoff) == Some(Unreachable)
  assert health.desired(Healthy, False, Disconnected) == Some(Unreachable)
  assert health.desired(Healthy, False, Connecting) == Some(Unreachable)
  assert health.desired(Unreachable, False, Backoff) == None
}

pub fn an_operators_degraded_and_a_decommissioned_node_are_left_alone_test() {
  // `Degraded` is the operator's "stop sending it new work": a connection
  // coming or going doesn't undo it.
  assert health.desired(Degraded, False, Connected) == None
  assert health.desired(Degraded, False, Backoff) == None
  // A node being retired isn't ours to change either.
  assert health.desired(Healthy, True, Backoff) == None
  assert health.desired(Unreachable, True, Connected) == None
}

// ------------------------------------------------------------ the actor

/// The actor, with scripted connection states, against committed rows (it
/// reads through its own connection, which can't see a test's transaction).
pub fn the_actor_records_what_the_connections_say_test() {
  let pool = process.new_name("health_test_db")
  let assert Ok(#(conn, pool_pid)) =
    db.start_stoppable(db.config_from_env(pool) |> pog.pool_size(2))
  let suffix = int.to_string(int.random(1_000_000_000))
  let assert Ok(region) = regions.create(conn, "health-" <> suffix, "test")
  let a = node(conn, region, "health-a-" <> suffix)
  let b = node(conn, region, "health-b-" <> suffix)

  let assert Ok(started) =
    health.start(health.Deps(
      db_pool: pool,
      statuses: statuses,
      interval_ms: 60_000,
    ))
  process.unlink(started.pid)

  // Both are connected: both become healthy.
  set_statuses([#(a, Connected), #(b, Connected)])
  health.check_now(started.data)
  assert recorded(conn, a) == Healthy
  assert recorded(conn, b) == Healthy

  // A's connection drops; B's doesn't.
  set_statuses([#(a, Backoff), #(b, Connected)])
  health.check_now(started.data)
  assert recorded(conn, a) == Unreachable
  assert recorded(conn, b) == Healthy

  // An operator drains B (degraded): its connection doesn't undo that, up
  // or down.
  let assert Ok(_) = nodes.update_health(conn, b, Degraded)
  set_statuses([#(a, Connected), #(b, Backoff)])
  health.check_now(started.data)
  assert recorded(conn, a) == Healthy
  assert recorded(conn, b) == Degraded

  // A node with no connector is not guessed about.
  set_statuses([])
  health.check_now(started.data)
  assert recorded(conn, a) == Healthy

  process.kill(started.pid)
  let _ =
    pog.query("delete from nodes where hostname like 'health-%'")
    |> pog.execute(conn)
  let _ =
    pog.query("delete from regions where name like 'health-%'")
    |> pog.execute(conn)
  db.stop(pool_pid)
}

fn node(conn: pog.Connection, region: regions.Region, name: String) -> NodeId {
  let assert Ok(created) =
    nodes.create(
      conn,
      region,
      name,
      name <> "@test",
      "test-mesh-public-key",
      "0.1.0",
      1000,
      2048,
      "cookie",
      51_820,
    )
  created.id
}

fn recorded(conn: pog.Connection, id: NodeId) -> nodes.HealthStatus {
  let assert Ok(n) = nodes.get_by_id(conn, id)
  n.health_status
}

fn statuses() -> List(#(NodeId, ConnectionState)) {
  ffi_statuses()
}

@external(erlang, "health_test_ffi", "statuses")
fn ffi_statuses() -> List(#(NodeId, ConnectionState))

@external(erlang, "health_test_ffi", "set_statuses")
fn set_statuses(statuses: List(#(NodeId, ConnectionState))) -> Nil
