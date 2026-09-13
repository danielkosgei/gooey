//// Typed CRUD for releases ("deploys"), wrapping the squirrel-generated
//// queries in `sql.gleam` with opaque IDs and `PersistenceError`.
////
//// `create` always chains off the application's latest release
//// (`previous_release_id`, see docs/data-model.md §1b) and computes the
//// next version number by reading the current latest release first.
//// That's a read-then-write race under concurrent deploys of the same
//// app - acceptable for this task's scope (a single control-plane
//// process, no concurrent-deploy guarantees yet); the scheduler task
//// should replace this with a DB-level sequence or locking read if that
//// becomes a real scenario.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{
  type ApplicationId, type ReleaseId, ReleaseId,
}
import control_plane/persistence/sql
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

pub type ReleaseStrategy {
  Cold
  Hot
}

pub type ReleaseStatus {
  Pending
  Building
  Built
  Failed
}

pub type Release {
  Release(
    id: ReleaseId,
    app_id: ApplicationId,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(ReleaseId),
    created_by: Uuid,
    created_at: Timestamp,
    /// Where the build's log output can be retrieved (both on success
    /// and failure - see control_plane/build/orchestrate.gleam). `None`
    /// until the build finishes (`complete_build` sets it), and for
    /// rows created before this column existed.
    build_log_ref: Option(String),
  )
}

/// Placeholder `artifact_ref` a release is created with before its
/// build has produced anything to name it after - `artifact_ref` is
/// content-hash-derived (see orchestrate.gleam), which doesn't exist
/// until the build succeeds. Never a valid *final* artifact_ref -
/// `complete_build` always overwrites it, on both success and failure.
pub const pending_artifact_ref = "pending"

/// Create a new release for an application, chaining off its current
/// latest release (if any).
pub fn create(
  db: pog.Connection,
  app_id: ApplicationId,
  artifact_ref: String,
  strategy: ReleaseStrategy,
  created_by: Uuid,
) -> Result(Release, PersistenceError) {
  use existing <- result.try(list_for_application(db, app_id))

  case existing {
    [] ->
      case
        sql.create_first_release(
          db,
          app_id.uuid,
          1,
          artifact_ref,
          to_sql_strategy(strategy),
          created_by,
        )
      {
        Ok(pog.Returned(_, [row])) -> Ok(from_create_first_row(row))
        Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
        Error(err) -> Error(error.from_query_error(err))
      }
    [latest, ..] ->
      case
        sql.create_release(
          db,
          app_id.uuid,
          latest.version + 1,
          artifact_ref,
          to_sql_strategy(strategy),
          latest.id.uuid,
          created_by,
        )
      {
        Ok(pog.Returned(_, [row])) -> Ok(from_create_row(row))
        Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
        Error(err) -> Error(error.from_query_error(err))
      }
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: ReleaseId,
) -> Result(Release, PersistenceError) {
  case sql.get_release_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) -> Ok(from_get_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_for_application(
  db: pog.Connection,
  app_id: ApplicationId,
) -> Result(List(Release), PersistenceError) {
  case sql.list_releases_for_application(db, app_id.uuid) {
    Ok(pog.Returned(_, rows)) -> Ok(list.map(rows, from_list_row))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn update_status(
  db: pog.Connection,
  id: ReleaseId,
  status: ReleaseStatus,
) -> Result(Release, PersistenceError) {
  case sql.update_release_status(db, id.uuid, to_sql_status(status)) {
    Ok(pog.Returned(_, [row])) -> Ok(from_update_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Creates a release row for a build that's about to run, before
/// there's anything to name an artifact after - see
/// `pending_artifact_ref`. `status` starts at `Pending` (the table's
/// own column default); call `update_status(Building)` once the
/// sandboxed build actually starts, then `complete_build` when it
/// finishes either way.
pub fn create_pending(
  db: pog.Connection,
  app_id: ApplicationId,
  strategy: ReleaseStrategy,
  created_by: Uuid,
) -> Result(Release, PersistenceError) {
  create(db, app_id, pending_artifact_ref, strategy, created_by)
}

/// Records a finished build: the real artifact_ref (only meaningful
/// when `status` is `Built` - a `Failed` build has no artifact, so
/// callers should pass `pending_artifact_ref` again in that case) and
/// where its log output can be retrieved, either way.
pub fn complete_build(
  db: pog.Connection,
  id: ReleaseId,
  artifact_ref: String,
  status: ReleaseStatus,
  build_log_ref: String,
) -> Result(Release, PersistenceError) {
  case
    sql.complete_release_build(
      db,
      id.uuid,
      artifact_ref,
      to_sql_status(status),
      build_log_ref,
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(from_complete_build_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn to_sql_strategy(strategy: ReleaseStrategy) -> sql.ReleaseStrategy {
  case strategy {
    Cold -> sql.Cold
    Hot -> sql.Hot
  }
}

fn from_sql_strategy(strategy: sql.ReleaseStrategy) -> ReleaseStrategy {
  case strategy {
    sql.Cold -> Cold
    sql.Hot -> Hot
  }
}

fn to_sql_status(status: ReleaseStatus) -> sql.ReleaseStatus {
  case status {
    Pending -> sql.Pending
    Building -> sql.Building
    Built -> sql.Built
    Failed -> sql.Failed
  }
}

fn from_sql_status(status: sql.ReleaseStatus) -> ReleaseStatus {
  case status {
    sql.Pending -> Pending
    sql.Building -> Building
    sql.Built -> Built
    sql.Failed -> Failed
  }
}

fn optional_release_id(id: Option(Uuid)) -> Option(ReleaseId) {
  case id {
    Some(uuid) -> Some(ReleaseId(uuid))
    None -> None
  }
}

fn from_create_first_row(row: sql.CreateFirstReleaseRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}

fn from_create_row(row: sql.CreateReleaseRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}

fn from_get_row(row: sql.GetReleaseByIdRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}

fn from_list_row(row: sql.ListReleasesForApplicationRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}

fn from_update_row(row: sql.UpdateReleaseStatusRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}

fn from_complete_build_row(row: sql.CompleteReleaseBuildRow) -> Release {
  Release(
    ReleaseId(row.id),
    ids.ApplicationId(row.app_id),
    row.version,
    row.artifact_ref,
    from_sql_strategy(row.strategy),
    from_sql_status(row.status),
    optional_release_id(row.previous_release_id),
    row.created_by,
    row.created_at,
    row.build_log_ref,
  )
}
