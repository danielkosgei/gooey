//// Which rootfs image each release boots from - see the
//// `create_release_images` migration's own comment on why this is
//// recorded per release rather than known only to the deploy that built
//// it. `deploy/rootfs_image.gleam` is this module's only caller.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type ReleaseId}
import control_plane/persistence/sql
import gleam/option.{type Option, None, Some}
import pog

pub type ReleaseImage {
  ReleaseImage(
    release_id: ReleaseId,
    rootfs_source: String,
    rootfs_sha256: String,
  )
}

/// Records (or replaces) `release_id`'s rootfs image.
pub fn record(
  db: pog.Connection,
  release_id: ReleaseId,
  rootfs_source: String,
  rootfs_sha256: String,
) -> Result(ReleaseImage, PersistenceError) {
  case
    sql.record_release_image(db, release_id.uuid, rootfs_source, rootfs_sha256)
  {
    Ok(pog.Returned(_, [row])) ->
      Ok(ReleaseImage(
        ids.ReleaseId(row.release_id),
        row.rootfs_source,
        row.rootfs_sha256,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from upsert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// `None` when no image has been built for `release_id` yet.
pub fn get(
  db: pog.Connection,
  release_id: ReleaseId,
) -> Result(Option(ReleaseImage), PersistenceError) {
  case sql.get_release_image(db, release_id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(
        Some(ReleaseImage(
          ids.ReleaseId(row.release_id),
          row.rootfs_source,
          row.rootfs_sha256,
        )),
      )
    Ok(pog.Returned(_, [])) -> Ok(None)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}
