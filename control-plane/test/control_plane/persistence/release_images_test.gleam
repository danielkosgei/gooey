import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/release_images
import control_plane/persistence/test_support.{with_db}
import gleam/option.{None, Some}
import youid/uuid

pub fn a_recorded_image_is_found_for_its_release_test() {
  use db <- with_db()
  let release = fixtures.release(db, fixtures.application(db))

  let assert Ok(_) =
    release_images.record(db, release.id, "http://images/a.ext4", "aaaa")

  let assert Ok(Some(image)) = release_images.get(db, release.id)
  assert image.release_id == release.id
  assert image.rootfs_source == "http://images/a.ext4"
  assert image.rootfs_sha256 == "aaaa"
}

pub fn recording_again_replaces_the_image_test() {
  use db <- with_db()
  let release = fixtures.release(db, fixtures.application(db))

  let assert Ok(_) =
    release_images.record(db, release.id, "http://images/old.ext4", "0001")
  let assert Ok(_) =
    release_images.record(db, release.id, "http://images/new.ext4", "0002")

  let assert Ok(Some(image)) = release_images.get(db, release.id)
  assert image.rootfs_source == "http://images/new.ext4"
  assert image.rootfs_sha256 == "0002"
}

pub fn a_release_without_an_image_has_none_test() {
  use db <- with_db()

  assert release_images.get(db, ids.ReleaseId(uuid.v4())) == Ok(None)
}
