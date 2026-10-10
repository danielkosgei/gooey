//// Typed CRUD for hot-upgrade attempts ("one instance's own
//// pending -> installed -> permanent -> failed journey through one
//// hot-upgrade try" - see the `hot_upgrade_attempts` migration's own
//// comment on why this is append-only history, not a single row
//// mutated in place), wrapping the squirrel-generated queries in
//// `sql.gleam`. `control_plane/hot_upgrade.gleam` is this module's
//// only caller.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{
  type HotUpgradeAttemptId, type InstanceId, type ReleaseId, HotUpgradeAttemptId,
}
import control_plane/persistence/sql
import gleam/list
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

/// `Failed`/`Pending` are this module's own application-level names -
/// the on-disk enum values are `errored`/`queued`, not `failed`/
/// `pending`, purely to dodge a squirrel-generated name collision with
/// `release_status`'s own `Failed`/`Pending` constructors in the same
/// generated module. See the migration's own comment.
pub type AttemptStatus {
  Pending
  Installed
  Permanent
  Failed
  /// Installed, failed the post-upgrade health gate, and the previous
  /// release was restored: the node is healthy on the old release.
  RolledBack
  /// Automatic rollback's states (see `control_plane/hot_rollout.gleam`):
  /// the upgrade has been handed to the node, ...
  Upgrading
  /// ... it is installed and in its soak window, ...
  Soaking
  /// ... it failed and is being reverted, ...
  RollingBack
  /// ... or reverting it failed too (the cold-redeploy fallback and its
  /// alert have been triggered).
  RollbackFailed
}

pub type Attempt {
  Attempt(
    id: HotUpgradeAttemptId,
    instance_id: InstanceId,
    from_release_id: ReleaseId,
    to_release_id: ReleaseId,
    status: AttemptStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

const no_detail = ""

/// Starts a new attempt at `Pending` - see `create_hot_upgrade_attempt.sql`'s
/// own comment on why this happens before node-agent is even asked to
/// relay anything.
pub fn create(
  db: pog.Connection,
  instance_id: InstanceId,
  from_release_id: ReleaseId,
  to_release_id: ReleaseId,
) -> Result(Attempt, PersistenceError) {
  case
    sql.create_hot_upgrade_attempt(
      db,
      instance_id.uuid,
      from_release_id.uuid,
      to_release_id.uuid,
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(from_create_row(row))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// `detail` is `None` for a clean transition (`Installed`/`Permanent`
/// with nothing more to say than the status itself) - squirrel
/// generated this query's own `detail` parameter as a plain non-null
/// `String` (it can't infer nullability from a bare `$3` the way it
/// can from a `returning` column), so `None` becomes `""` on the way
/// in; `list_for_instance`/the row this returns still decode the
/// column's real nullability correctly either way.
pub fn update_status(
  db: pog.Connection,
  id: HotUpgradeAttemptId,
  status: AttemptStatus,
  detail: Option(String),
) -> Result(Attempt, PersistenceError) {
  case
    sql.update_hot_upgrade_attempt_status(
      db,
      id.uuid,
      to_sql_status(status),
      option.unwrap(detail, no_detail),
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(from_update_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Starts an attempt that belongs to hot rollout `hot_deploy_id`.
pub fn create_for_deploy(
  db: pog.Connection,
  instance_id: InstanceId,
  from_release_id: ReleaseId,
  to_release_id: ReleaseId,
  hot_deploy_id: Uuid,
) -> Result(Attempt, PersistenceError) {
  case
    sql.create_hot_upgrade_attempt_for_deploy(
      db,
      instance_id.uuid,
      from_release_id.uuid,
      to_release_id.uuid,
      hot_deploy_id,
    )
  {
    Ok(pog.Returned(_, [row])) ->
      Ok(Attempt(
        HotUpgradeAttemptId(row.id),
        ids.InstanceId(row.instance_id),
        ids.ReleaseId(row.from_release_id),
        ids.ReleaseId(row.to_release_id),
        from_sql_status(row.status),
        row.detail,
        row.created_at,
        row.updated_at,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// A rollout's attempts, in the order they started.
pub fn list_for_deploy(
  db: pog.Connection,
  hot_deploy_id: Uuid,
) -> Result(List(Attempt), PersistenceError) {
  case sql.list_hot_upgrade_attempts_for_deploy(db, hot_deploy_id) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Attempt(
            HotUpgradeAttemptId(row.id),
            ids.InstanceId(row.instance_id),
            ids.ReleaseId(row.from_release_id),
            ids.ReleaseId(row.to_release_id),
            from_sql_status(row.status),
            row.detail,
            row.created_at,
            row.updated_at,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_for_instance(
  db: pog.Connection,
  instance_id: InstanceId,
) -> Result(List(Attempt), PersistenceError) {
  case sql.list_hot_upgrade_attempts_for_instance(db, instance_id.uuid) {
    Ok(pog.Returned(_, rows)) -> Ok(list.map(rows, from_list_row))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn to_sql_status(status: AttemptStatus) -> sql.HotUpgradeStatus {
  case status {
    Pending -> sql.Queued
    Installed -> sql.Installed
    Permanent -> sql.Permanent
    Failed -> sql.Errored
    RolledBack -> sql.RolledBack
    Upgrading -> sql.Upgrading
    Soaking -> sql.Soaking
    RollingBack -> sql.RollingBack
    RollbackFailed -> sql.RollbackFailed
  }
}

pub fn from_sql_status(status: sql.HotUpgradeStatus) -> AttemptStatus {
  case status {
    sql.Queued -> Pending
    sql.Installed -> Installed
    sql.Permanent -> Permanent
    sql.Errored -> Failed
    sql.RolledBack -> RolledBack
    sql.Upgrading -> Upgrading
    sql.Soaking -> Soaking
    sql.RollingBack -> RollingBack
    sql.RollbackFailed -> RollbackFailed
  }
}

/// Whether `status` is still in motion - neither committed nor finished
/// rolling back.
pub fn is_active(status: AttemptStatus) -> Bool {
  case status {
    Pending | Installed | Upgrading | Soaking | RollingBack -> True
    Permanent | Failed | RolledBack | RollbackFailed -> False
  }
}

fn from_create_row(row: sql.CreateHotUpgradeAttemptRow) -> Attempt {
  Attempt(
    HotUpgradeAttemptId(row.id),
    ids.InstanceId(row.instance_id),
    ids.ReleaseId(row.from_release_id),
    ids.ReleaseId(row.to_release_id),
    from_sql_status(row.status),
    row.detail,
    row.created_at,
    row.updated_at,
  )
}

fn from_update_row(row: sql.UpdateHotUpgradeAttemptStatusRow) -> Attempt {
  Attempt(
    HotUpgradeAttemptId(row.id),
    ids.InstanceId(row.instance_id),
    ids.ReleaseId(row.from_release_id),
    ids.ReleaseId(row.to_release_id),
    from_sql_status(row.status),
    row.detail,
    row.created_at,
    row.updated_at,
  )
}

fn from_list_row(row: sql.ListHotUpgradeAttemptsForInstanceRow) -> Attempt {
  Attempt(
    HotUpgradeAttemptId(row.id),
    ids.InstanceId(row.instance_id),
    ids.ReleaseId(row.from_release_id),
    ids.ReleaseId(row.to_release_id),
    from_sql_status(row.status),
    row.detail,
    row.created_at,
    row.updated_at,
  )
}
