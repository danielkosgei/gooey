//// Integration test for the cluster manager's reconciliation against
//// real persistence: does it start a connector per registered node, and
//// does removing a node (decommissioning it) stop and drop that
//// connector? This is the "control plane restarts and must re-derive
//// its connections from the database, not trust in-memory state" case
//// from the task brief.
////
//// Uses real `node_connector`s wired the same way production does
//// (`node_connector.real_connect`, not a fake) - they won't actually
//// reach the fake node names created below, so they'll sit in `Backoff`,
//// but that's fine: this test is about the manager's bookkeeping
//// (does a connector exist and answer status queries for each
//// registered node), not about connectivity itself, which
//// node_connector_test.gleam already covers with fakes.
////
//// Not wrapped in a rolled-back transaction like the persistence suite:
//// the manager resolves its own connection via `pog.named_connection`,
//// which would deadlock against a single held transaction connection
//// (see test_support.gleam's module doc for why persistence tests use
//// transactions - that trick doesn't fit here). Rows are committed and
//// explicitly cleaned up at the end instead.

import control_plane/clustering/dist_test_support.{ensure_test_node_alive}
import control_plane/clustering/manager
import control_plane/clustering/node_connector
import control_plane/persistence/db
import control_plane/persistence/ids.{type NodeId, type RegionId}
import control_plane/persistence/nodes
import control_plane/persistence/regions
import gleam/erlang/process
import gleam/list
import gleam/otp/factory_supervisor as factory
import pog
import youid/uuid

fn wait_until(f: fn() -> a, predicate: fn(a) -> Bool, tries_left: Int) -> a {
  let value = f()
  case predicate(value), tries_left {
    True, _ -> value
    False, 0 -> value
    False, _ -> {
      process.sleep(20)
      wait_until(f, predicate, tries_left - 1)
    }
  }
}

pub fn reconciles_added_and_removed_nodes_test() {
  ensure_test_node_alive()

  let db_pool_name = process.new_name("manager_test_db")
  let assert Ok(_) = db.connect(db_pool_name)
  let conn = pog.named_connection(db_pool_name)

  let assert Ok(region) = regions.create(conn, "manager-test-region", "test")
  let assert Ok(node_a) =
    nodes.create(
      conn,
      region.id,
      "manager-test-a",
      "manager-test-a@localhost",
      "key-a",
      "10.0.0.101",
      "0.1.0",
      1000,
      2048,
      "cookie-a",
    )
  let assert Ok(node_b) =
    nodes.create(
      conn,
      region.id,
      "manager-test-b",
      "manager-test-b@localhost",
      "key-b",
      "10.0.0.102",
      "0.1.0",
      1000,
      2048,
      "cookie-b",
    )

  let node_factory_name = process.new_name("manager_test_node_factory")
  let assert Ok(_) =
    factory.worker_child(fn(node) {
      node_connector.start(
        node,
        node_connector.default_backoff,
        node_connector.real_connect,
      )
    })
    |> factory.named(node_factory_name)
    |> factory.start

  let manager_name = process.new_name("manager_test_manager")
  let assert Ok(started) =
    manager.start(db_pool_name, node_factory_name, manager_name)

  let statuses =
    wait_until(
      fn() { manager.get_statuses(started.data) },
      fn(s) { list.length(s) == 2 },
      50,
    )
  let node_ids = list.map(statuses, fn(pair) { pair.0 })
  assert list.contains(node_ids, node_a.id)
  assert list.contains(node_ids, node_b.id)

  // Decommissioning is a raw query rather than a persistence.gleam
  // function: soft-deleting a node isn't part of this task's scope (no
  // `nodes.decommission` wrapper exists yet), but the manager's
  // reconcile logic needs to be proven against it regardless.
  decommission(conn, node_b.id)
  manager.reconcile_now(started.data)

  let after_removal =
    wait_until(
      fn() { manager.get_statuses(started.data) },
      fn(s) { list.length(s) == 1 },
      50,
    )
  let remaining_ids = list.map(after_removal, fn(pair) { pair.0 })
  assert remaining_ids == [node_a.id]

  cleanup(conn, region.id, [node_a.id, node_b.id])
}

fn decommission(db: pog.Connection, node_id: NodeId) -> Nil {
  let assert Ok(_) =
    "update nodes set decommissioned_at = (now() at time zone 'utc') where id = $1"
    |> pog.query
    |> pog.parameter(pog.text(uuid.to_string(node_id.uuid)))
    |> pog.execute(db)
  Nil
}

fn cleanup(
  db: pog.Connection,
  region_id: RegionId,
  node_ids: List(NodeId),
) -> Nil {
  list.each(node_ids, fn(node_id) {
    let assert Ok(_) =
      "delete from nodes where id = $1"
      |> pog.query
      |> pog.parameter(pog.text(uuid.to_string(node_id.uuid)))
      |> pog.execute(db)
    Nil
  })
  let assert Ok(_) =
    "delete from regions where id = $1"
    |> pog.query
    |> pog.parameter(pog.text(uuid.to_string(region_id.uuid)))
    |> pog.execute(db)
  Nil
}
