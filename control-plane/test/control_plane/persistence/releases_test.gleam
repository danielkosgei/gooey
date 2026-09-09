import control_plane/persistence/error
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/releases
import control_plane/persistence/sql
import control_plane/persistence/test_support.{with_db}
import gleam/list
import gleam/option.{None, Some}
import youid/uuid

pub fn first_release_has_no_previous_release_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let assert Ok(release) =
    releases.create(
      db,
      app.id,
      "oci://registry/acme/web:1",
      releases.Cold,
      uuid.v4(),
    )
  assert release.version == 1
  assert release.previous_release_id == None

  let assert Ok(fetched) = releases.get_by_id(db, release.id)
  assert fetched.id == release.id
}

pub fn second_release_chains_off_the_first_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let assert Ok(first) =
    releases.create(
      db,
      app.id,
      "oci://registry/acme/web:1",
      releases.Cold,
      uuid.v4(),
    )
  let assert Ok(second) =
    releases.create(
      db,
      app.id,
      "oci://registry/acme/web:2",
      releases.Hot,
      uuid.v4(),
    )

  assert second.version == 2
  assert second.previous_release_id == Some(first.id)

  // The chain rollback walks (docs/data-model.md §1b): newest first.
  let assert Ok(all_releases) = releases.list_for_application(db, app.id)
  assert list.map(all_releases, fn(r) { r.id }) == [second.id, first.id]
}

pub fn update_status_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let assert Ok(release) =
    releases.create(
      db,
      app.id,
      "oci://registry/acme/web:1",
      releases.Cold,
      uuid.v4(),
    )
  assert release.status == releases.Pending

  let assert Ok(updated) =
    releases.update_status(db, release.id, releases.Built)
  assert updated.status == releases.Built

  let assert Ok(fetched) = releases.get_by_id(db, release.id)
  assert fetched.status == releases.Built
}

pub fn create_with_nonexistent_application_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let nonexistent_app = ids.ApplicationId(uuid.v4())
  let assert Error(error.ForeignKeyViolation(constraint)) =
    releases.create(
      db,
      nonexistent_app,
      "oci://registry/acme/web:1",
      releases.Cold,
      uuid.v4(),
    )
  assert constraint == "releases_app_id_fkey"
}

/// `releases.create` computes the next version number itself, so it can
/// never produce a duplicate through the normal API. To prove the *unique
/// (app_id, version)* constraint is real, this drops to the
/// squirrel-generated query directly with a version that already exists.
pub fn duplicate_version_is_a_unique_violation_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let assert Ok(_first) =
    releases.create(
      db,
      app.id,
      "oci://registry/acme/web:1",
      releases.Cold,
      uuid.v4(),
    )

  let assert Error(query_error) =
    sql.create_first_release(
      db,
      app.id.uuid,
      1,
      "oci://registry/acme/web:1-again",
      sql.Cold,
      uuid.v4(),
    )
  let assert error.UniqueViolation(constraint) =
    error.from_query_error(query_error)
  assert constraint == "releases_app_id_version_key"
}
