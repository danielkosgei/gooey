//// Hot rollouts: one row per rollout of a placement to a new release,
//// moving through the automatic-rollback state machine (see the
//// `create_hot_deploys` migration and `control_plane/hot_rollout.gleam`,
//// this module's only caller besides `hot_upgrade.gleam`).

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/hot_upgrade_attempts.{type AttemptStatus}
import control_plane/persistence/ids.{
  type PlacementId, type ReleaseId, PlacementId, ReleaseId,
}
import control_plane/persistence/sql
import gleam/int
import gleam/list
import gleam/option.{type Option}
import pog
import youid/uuid.{type Uuid}

pub type HotDeploy {
  HotDeploy(
    id: Uuid,
    placement_id: PlacementId,
    from_release_id: ReleaseId,
    to_release_id: ReleaseId,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
    /// The same states an attempt moves through - `Upgrading`,
    /// `Soaking`, `Permanent` (committed), `RollingBack`, `RolledBack`,
    /// `RollbackFailed`.
    status: AttemptStatus,
    reason: Option(String),
  )
}

pub type NewHotDeploy {
  NewHotDeploy(
    placement_id: PlacementId,
    from_release_id: ReleaseId,
    to_release_id: ReleaseId,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
  )
}

pub type CreateError {
  /// The placement already has an active rollout - the deploy lock.
  AlreadyActive
  CreateFailed(PersistenceError)
}

pub fn create(
  db: pog.Connection,
  new: NewHotDeploy,
) -> Result(HotDeploy, CreateError) {
  case
    sql.create_hot_deploy(
      db,
      new.placement_id.uuid,
      new.from_release_id.uuid,
      new.to_release_id.uuid,
      new.release_app,
      new.from_vsn,
      new.to_vsn,
      new.package_source,
      new.package_sha256,
    )
  {
    Ok(pog.Returned(_, [r])) ->
      Ok(from_columns(
        r.id,
        r.placement_id,
        r.from_release_id,
        r.to_release_id,
        r.release_app,
        r.from_vsn,
        r.to_vsn,
        r.package_source,
        r.package_sha256,
        r.status,
        r.reason,
      ))
    Ok(_) ->
      Error(
        CreateFailed(error.Other("expected exactly one row back from insert")),
      )
    Error(pog.ConstraintViolated(_, "hot_deploys_one_active_per_placement", _)) ->
      Error(AlreadyActive)
    Error(err) -> Error(CreateFailed(error.from_query_error(err)))
  }
}

/// `reason` is stored as given - `""` when there's nothing to add.
pub fn update_status(
  db: pog.Connection,
  id: Uuid,
  status: AttemptStatus,
  reason: String,
) -> Result(HotDeploy, PersistenceError) {
  case
    sql.update_hot_deploy_status(
      db,
      id,
      hot_upgrade_attempts.to_sql_status(status),
      reason,
    )
  {
    Ok(pog.Returned(_, [r])) ->
      Ok(from_columns(
        r.id,
        r.placement_id,
        r.from_release_id,
        r.to_release_id,
        r.release_app,
        r.from_vsn,
        r.to_vsn,
        r.package_source,
        r.package_sha256,
        r.status,
        r.reason,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get(
  db: pog.Connection,
  id: Uuid,
) -> Result(HotDeploy, PersistenceError) {
  case sql.get_hot_deploy(db, id) {
    Ok(pog.Returned(_, [r])) ->
      Ok(from_columns(
        r.id,
        r.placement_id,
        r.from_release_id,
        r.to_release_id,
        r.release_app,
        r.from_vsn,
        r.to_vsn,
        r.package_source,
        r.package_sha256,
        r.status,
        r.reason,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Rollouts still upgrading, soaking or rolling back - what a restarted
/// control plane has to resume.
pub fn list_active(
  db: pog.Connection,
) -> Result(List(HotDeploy), PersistenceError) {
  case sql.list_active_hot_deploys(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(r) {
          from_columns(
            r.id,
            r.placement_id,
            r.from_release_id,
            r.to_release_id,
            r.release_app,
            r.from_vsn,
            r.to_vsn,
            r.package_source,
            r.package_sha256,
            r.status,
            r.reason,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Rollouts of `placement_id` that ended rolled back within the last
/// `within_seconds`.
pub fn recent_rollbacks(
  db: pog.Connection,
  placement_id: PlacementId,
  within_seconds: Int,
) -> Result(Int, PersistenceError) {
  case
    sql.count_recent_hot_rollbacks(
      db,
      placement_id.uuid,
      int.to_float(within_seconds),
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(row.rollbacks)
    Ok(_) -> Error(error.Other("expected exactly one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Earlier rollouts of `placement_id` to `release_id` that rolled back.
pub fn failed_rollouts_to(
  db: pog.Connection,
  placement_id: PlacementId,
  release_id: ReleaseId,
) -> Result(Int, PersistenceError) {
  case
    sql.count_failed_hot_deploys_to_release(
      db,
      placement_id.uuid,
      release_id.uuid,
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(row.failures)
    Ok(_) -> Error(error.Other("expected exactly one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn from_columns(
  id: Uuid,
  placement_id: Uuid,
  from_release_id: Uuid,
  to_release_id: Uuid,
  release_app: String,
  from_vsn: String,
  to_vsn: String,
  package_source: String,
  package_sha256: String,
  status: sql.HotUpgradeStatus,
  reason: Option(String),
) -> HotDeploy {
  HotDeploy(
    id:,
    placement_id: PlacementId(placement_id),
    from_release_id: ReleaseId(from_release_id),
    to_release_id: ReleaseId(to_release_id),
    release_app:,
    from_vsn:,
    to_vsn:,
    package_source:,
    package_sha256:,
    status: hot_upgrade_attempts.from_sql_status(status),
    reason:,
  )
}
