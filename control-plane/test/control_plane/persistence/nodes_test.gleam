import control_plane/persistence/error
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/nodes
import control_plane/persistence/regions
import control_plane/persistence/test_support.{with_db}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import youid/uuid

pub fn create_and_get_by_id_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let assert Ok(node) =
    nodes.create(
      db,
      region,
      "node-1.eu-central.gooey.internal",
      "gooey@10.100.4.7",
      "abcdef0123456789abcdef0123456789abcdef0123=",
      "0.1.0",
      2000,
      4096,
      "cookie-1",
      51_820,
    )
  assert node.hostname == "node-1.eu-central.gooey.internal"
  assert node.health_status == nodes.Unreachable
  assert node.last_heartbeat_at == None
  assert node.dist_cookie == "cookie-1"
  assert node.wg_listen_port == 51_820
  // Deterministic, per docs/wireguard-mesh.md: same region -> same /24.
  assert string.starts_with(
    node.mesh_ip,
    "10.100." <> int.to_string(region.region_index) <> ".",
  )

  let assert Ok(fetched) = nodes.get_by_id(db, node.id)
  assert fetched.id == node.id
  assert fetched.mesh_ip == node.mesh_ip
}

pub fn list_for_region_test() {
  use db <- with_db()

  let region = fixtures.region_named(db, "eu-central")
  let other_region = fixtures.region_named(db, "us-east")
  fixtures.node(db, region, "gooey@node-1", "c")
  fixtures.node(db, region, "gooey@node-2", "c")
  fixtures.node(db, other_region, "gooey@node-3", "c")

  let assert Ok(in_region) = nodes.list_for_region(db, region.id)
  assert list.length(in_region) == 2
}

pub fn update_health_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let node = fixtures.node(db, region, "gooey@node-1", "c")

  let assert Ok(updated) = nodes.update_health(db, node.id, nodes.Healthy)
  assert updated.health_status == nodes.Healthy
  assert updated.last_heartbeat_at != None

  let assert Ok(fetched) = nodes.get_by_id(db, node.id)
  assert fetched.health_status == nodes.Healthy
}

pub fn create_with_nonexistent_region_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let nonexistent_region =
    regions.Region(
      id: ids.RegionId(uuid.v4()),
      name: "nonexistent",
      provider: "nonexistent",
      region_index: 1,
    )
  let assert Error(error.ForeignKeyViolation(constraint)) =
    nodes.create(
      db,
      nonexistent_region,
      "node-1",
      "gooey@node-1",
      "key-1",
      "0.1.0",
      1000,
      2048,
      "cookie",
      51_820,
    )
  assert constraint == "nodes_region_id_fkey"
}

pub fn duplicate_erlang_node_name_is_a_unique_violation_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let assert Ok(_) =
    nodes.create(
      db,
      region,
      "node-1",
      "gooey@node-1",
      "key-1",
      "0.1.0",
      1000,
      2048,
      "cookie",
      51_820,
    )
  let assert Error(error.UniqueViolation(constraint)) =
    nodes.create(
      db,
      region,
      "node-2",
      "gooey@node-1",
      "key-2",
      "0.1.0",
      1000,
      2048,
      "cookie",
      51_820,
    )
  assert constraint == "nodes_erlang_node_name_key"
}
