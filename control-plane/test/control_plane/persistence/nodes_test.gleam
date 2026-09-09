import control_plane/persistence/error
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/nodes
import control_plane/persistence/test_support.{with_db}
import gleam/list
import gleam/option.{None}
import youid/uuid

pub fn create_and_get_by_id_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let assert Ok(node) =
    nodes.create(
      db,
      region.id,
      "node-1.eu-central.gooey.internal",
      "gooey@10.100.4.7",
      "abcdef0123456789abcdef0123456789abcdef0123=",
      "10.100.4.7",
      "0.1.0",
      2000,
      4096,
    )
  assert node.hostname == "node-1.eu-central.gooey.internal"
  assert node.health_status == nodes.Unreachable
  assert node.last_heartbeat_at == None

  let assert Ok(fetched) = nodes.get_by_id(db, node.id)
  assert fetched.id == node.id
}

pub fn list_for_region_test() {
  use db <- with_db()

  let region = fixtures.region_named(db, "eu-central")
  let other_region = fixtures.region_named(db, "us-east")
  let assert Ok(_) =
    nodes.create(
      db,
      region.id,
      "node-1",
      "gooey@node-1",
      "key-1",
      "10.0.0.1",
      "0.1.0",
      1000,
      2048,
    )
  let assert Ok(_) =
    nodes.create(
      db,
      region.id,
      "node-2",
      "gooey@node-2",
      "key-2",
      "10.0.0.2",
      "0.1.0",
      1000,
      2048,
    )
  let assert Ok(_) =
    nodes.create(
      db,
      other_region.id,
      "node-3",
      "gooey@node-3",
      "key-3",
      "10.0.0.3",
      "0.1.0",
      1000,
      2048,
    )

  let assert Ok(in_region) = nodes.list_for_region(db, region.id)
  assert list.length(in_region) == 2
}

pub fn update_health_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let assert Ok(node) =
    nodes.create(
      db,
      region.id,
      "node-1",
      "gooey@node-1",
      "key-1",
      "10.0.0.1",
      "0.1.0",
      1000,
      2048,
    )

  let assert Ok(updated) = nodes.update_health(db, node.id, nodes.Healthy)
  assert updated.health_status == nodes.Healthy
  assert updated.last_heartbeat_at != None

  let assert Ok(fetched) = nodes.get_by_id(db, node.id)
  assert fetched.health_status == nodes.Healthy
}

pub fn create_with_nonexistent_region_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let nonexistent_region = ids.RegionId(uuid.v4())
  let assert Error(error.ForeignKeyViolation(constraint)) =
    nodes.create(
      db,
      nonexistent_region,
      "node-1",
      "gooey@node-1",
      "key-1",
      "10.0.0.1",
      "0.1.0",
      1000,
      2048,
    )
  assert constraint == "nodes_region_id_fkey"
}

pub fn duplicate_erlang_node_name_is_a_unique_violation_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let assert Ok(_) =
    nodes.create(
      db,
      region.id,
      "node-1",
      "gooey@node-1",
      "key-1",
      "10.0.0.1",
      "0.1.0",
      1000,
      2048,
    )
  let assert Error(error.UniqueViolation(constraint)) =
    nodes.create(
      db,
      region.id,
      "node-2",
      "gooey@node-1",
      "key-2",
      "10.0.0.2",
      "0.1.0",
      1000,
      2048,
    )
  assert constraint == "nodes_erlang_node_name_key"
}
