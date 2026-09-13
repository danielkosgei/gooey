import control_plane/persistence/error
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/instances
import control_plane/persistence/placements
import control_plane/persistence/test_support.{with_db}
import gleam/dict
import youid/uuid

pub fn create_starts_an_instance_at_starting_test() {
  use db <- with_db()

  let #(placement, node, release) = a_placement(db)

  let assert Ok(instance) =
    instances.create(db, placement.id, node.id, release.id)
  assert instance.placement_id == placement.id
  assert instance.node_id == node.id
  assert instance.release_id == release.id
  assert instance.status == instances.Starting

  let assert Ok(fetched) = instances.get_by_id(db, instance.id)
  assert fetched.id == instance.id
}

pub fn update_status_transitions_an_instance_test() {
  use db <- with_db()

  let #(placement, node, release) = a_placement(db)
  let assert Ok(instance) =
    instances.create(db, placement.id, node.id, release.id)

  let assert Ok(running) =
    instances.update_status(db, instance.id, instances.Running)
  assert running.status == instances.Running

  let assert Ok(draining) =
    instances.update_status(db, instance.id, instances.Draining)
  assert draining.status == instances.Draining

  // The `failed` Postgres enum label was renamed to `crashed`
  // (migration 20260913170630) purely to dodge a squirrel codegen
  // collision with `release_status.failed` - this instance module's
  // own `Failed` constructor is unaffected, which is exactly the
  // point: nothing outside `instances.gleam` should have to know the
  // on-disk label changed.
  let assert Ok(failed) =
    instances.update_status(db, instance.id, instances.Failed)
  assert failed.status == instances.Failed
}

pub fn update_status_of_a_nonexistent_instance_is_not_found_test() {
  use db <- with_db()

  let nonexistent = ids.InstanceId(uuid.v4())
  assert instances.update_status(db, nonexistent, instances.Running)
    == Error(error.NotFound)
}

/// Doesn't assert a specific order: `started_at` is whole-second
/// precision (a `timestamp` column, no fractional seconds), so two
/// instances created back-to-back within the same test can
/// legitimately land on the same second, making "newest first"
/// genuinely ambiguous between them. What this test actually checks -
/// every instance under the placement comes back, none dropped - holds
/// regardless.
pub fn list_for_placement_returns_every_instance_test() {
  use db <- with_db()

  let #(placement, node, release) = a_placement(db)
  let assert Ok(first) = instances.create(db, placement.id, node.id, release.id)
  let assert Ok(second) =
    instances.create(db, placement.id, node.id, release.id)

  let assert Ok(all) = instances.list_for_placement(db, placement.id)
  assert all == [second, first] || all == [first, second]
}

pub fn count_active_by_node_only_counts_starting_and_running_test() {
  use db <- with_db()

  let #(placement, node, release) = a_placement(db)
  let assert Ok(_starting) =
    instances.create(db, placement.id, node.id, release.id)
  let assert Ok(running_source) =
    instances.create(db, placement.id, node.id, release.id)
  let assert Ok(_running) =
    instances.update_status(db, running_source.id, instances.Running)
  let assert Ok(draining_source) =
    instances.create(db, placement.id, node.id, release.id)
  let assert Ok(_draining) =
    instances.update_status(db, draining_source.id, instances.Draining)

  let assert Ok(counts) = instances.count_active_by_node(db)
  // `starting` (unchanged) + the one moved to `running` = 2 active;
  // the one moved to `draining` no longer counts.
  assert dict.get(counts, node.id) == Ok(2)
}

pub fn a_node_with_no_active_instances_is_absent_from_the_count_test() {
  use db <- with_db()

  let region = fixtures.region(db)
  let node = fixtures.node(db, region, "count-absent@node", "cookie")

  let assert Ok(counts) = instances.count_active_by_node(db)
  assert dict.get(counts, node.id) == Error(Nil)
}

pub fn create_with_a_nonexistent_node_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let release = fixtures.release(db, app)
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, release.id, 1)
  let nonexistent_node = ids.NodeId(uuid.v4())

  let assert Error(error.ForeignKeyViolation(constraint)) =
    instances.create(db, placement.id, nonexistent_node, release.id)
  assert constraint == "instances_node_id_fkey"
}

fn a_placement(db) {
  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let release = fixtures.release(db, app)
  let node = fixtures.node(db, region, "instances-test@node", "cookie")
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, release.id, 1)
  #(placement, node, release)
}
