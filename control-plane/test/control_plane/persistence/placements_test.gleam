import control_plane/persistence/error
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/placements
import control_plane/persistence/test_support.{with_db}
import youid/uuid

pub fn upsert_creates_a_new_placement_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let release = fixtures.release(db, app)

  let assert Ok(created) =
    placements.upsert(db, app.id, region.id, release.id, 3)
  assert created.app_id == app.id
  assert created.region_id == region.id
  assert created.desired_release_id == release.id
  assert created.desired_replica_count == 3

  let assert Ok(fetched) = placements.get_for_app_region(db, app.id, region.id)
  assert fetched.id == created.id
}

/// The `placements_app_id_region_id_key` unique constraint means a
/// second `upsert` for the same app+region updates the existing row in
/// place rather than creating a second one - exactly what a cold
/// deploy of a new release for an app already running somewhere needs
/// (`docs/data-model.md` §1a: "set Placement.desired_release_id", not
/// create a second Placement).
pub fn upsert_updates_desired_state_in_place_for_an_existing_placement_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let first_release = fixtures.release(db, app)
  let second_release = fixtures.release(db, app)

  let assert Ok(created) =
    placements.upsert(db, app.id, region.id, first_release.id, 1)
  let assert Ok(updated) =
    placements.upsert(db, app.id, region.id, second_release.id, 5)

  assert updated.id == created.id
  assert updated.desired_release_id == second_release.id
  assert updated.desired_replica_count == 5

  let assert Ok(fetched) = placements.get_for_app_region(db, app.id, region.id)
  assert fetched.desired_release_id == second_release.id
  assert fetched.desired_replica_count == 5
}

/// An app can have many placements - one per region it runs in
/// (`docs/data-model.md` §2.7) - so upserting a *different* region for
/// the same app must create a second, independent row rather than
/// colliding with the first.
pub fn an_app_can_have_independent_placements_in_different_regions_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let eu = fixtures.region_named(db, "eu-deploy-test")
  let us = fixtures.region_named(db, "us-deploy-test")
  let release = fixtures.release(db, app)

  let assert Ok(eu_placement) =
    placements.upsert(db, app.id, eu.id, release.id, 1)
  let assert Ok(us_placement) =
    placements.upsert(db, app.id, us.id, release.id, 2)

  assert eu_placement.id != us_placement.id
  assert eu_placement.region_id == eu.id
  assert us_placement.region_id == us.id
}

pub fn get_for_app_region_is_not_found_when_no_placement_exists_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)

  assert placements.get_for_app_region(db, app.id, region.id)
    == Error(error.NotFound)
}

pub fn upsert_with_a_nonexistent_release_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let nonexistent_release = ids.ReleaseId(uuid.v4())

  let assert Error(error.ForeignKeyViolation(constraint)) =
    placements.upsert(db, app.id, region.id, nonexistent_release, 1)
  assert constraint == "placements_desired_release_id_fkey"
}
