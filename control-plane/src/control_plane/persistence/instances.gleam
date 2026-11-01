//// Typed CRUD for instances ("actual state: one running copy, on one
//// node" - see `docs/data-model.md` §2.8), wrapping the squirrel-
//// generated queries in `sql.gleam`. Creating an instance, changing its
//// status and changing its release each ring the edge gateway's doorbell
//// (`routing_signal`): they are what the edges route by. Like `placements.gleam`, the
//// `instances` table has existed since the initial migration; this is
//// its first Gleam caller.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{
  type InstanceId, type NodeId, type PlacementId, type ReleaseId, InstanceId,
}
import control_plane/persistence/routing_signal
import control_plane/persistence/sql
import gleam/dict.{type Dict}
import gleam/list
import gleam/time/timestamp.{type Timestamp}
import pog

pub type InstanceStatus {
  Starting
  Running
  Draining
  Stopped
  Failed
}

pub type Instance {
  Instance(
    id: InstanceId,
    placement_id: PlacementId,
    node_id: NodeId,
    release_id: ReleaseId,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Records a new instance about to be provisioned, always starting at
/// `Starting` - see `create_instance.sql`'s own comment on why this
/// happens *before* the node agent is even asked to boot anything.
pub fn create(
  db: pog.Connection,
  placement_id: PlacementId,
  node_id: NodeId,
  release_id: ReleaseId,
) -> Result(Instance, PersistenceError) {
  case
    sql.create_instance(db, placement_id.uuid, node_id.uuid, release_id.uuid)
  {
    Ok(pog.Returned(_, [row])) -> {
      routing_signal.ring()
      Ok(from_create_row(row))
    }
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn update_status(
  db: pog.Connection,
  id: InstanceId,
  status: InstanceStatus,
) -> Result(Instance, PersistenceError) {
  case sql.update_instance_status(db, id.uuid, to_sql_status(status)) {
    Ok(pog.Returned(_, [row])) -> {
      routing_signal.ring()
      Ok(from_update_row(row))
    }
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Repoints an instance at the release it's actually running - unlike
/// a cold deploy (a brand-new `Instance` row per release), a hot
/// upgrade keeps the same instance alive and just changes what code it
/// runs, so `control_plane/hot_upgrade.gleam` calls this once an
/// attempt reaches `Permanent` rather than creating a new row.
pub fn update_release(
  db: pog.Connection,
  id: InstanceId,
  release_id: ReleaseId,
) -> Result(Instance, PersistenceError) {
  case sql.update_instance_release(db, id.uuid, release_id.uuid) {
    Ok(pog.Returned(_, [row])) -> {
      routing_signal.ring()
      Ok(from_update_release_row(row))
    }
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: InstanceId,
) -> Result(Instance, PersistenceError) {
  case sql.get_instance_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) -> Ok(from_get_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_for_placement(
  db: pog.Connection,
  placement_id: PlacementId,
) -> Result(List(Instance), PersistenceError) {
  case sql.list_instances_for_placement(db, placement_id.uuid) {
    Ok(pog.Returned(_, rows)) -> Ok(list.map(rows, from_list_row))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// An instance whose runtime health is worth sampling, and where to ask.
pub type Observable {
  Observable(instance_id: InstanceId, node_id: NodeId, mesh_ip: String)
}

/// Running or draining instances on nodes that are not unreachable (a
/// starting one has no BEAM to ask yet) - what `observe/collector` polls.
pub fn list_observable(
  db: pog.Connection,
) -> Result(List(Observable), PersistenceError) {
  case sql.list_observable_instances(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Observable(
            InstanceId(row.instance_id),
            ids.NodeId(row.node_id),
            row.mesh_ip,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Fleet-wide active-instance counts (status `Starting` or `Running` -
/// anything actually holding capacity right now), keyed by node - what
/// `control_plane/deploy.gleam` uses to resync the scheduler's capacity
/// view before every placement decision. A node with no active
/// instances is simply absent from the result, not present with `0`;
/// callers should treat a missing key as zero.
pub fn count_active_by_node(
  db: pog.Connection,
) -> Result(Dict(NodeId, Int), PersistenceError) {
  case sql.count_active_instances_by_node(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.fold(rows, dict.new(), fn(acc, row) {
          dict.insert(acc, ids.NodeId(row.node_id), row.active_count)
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn to_sql_status(status: InstanceStatus) -> sql.InstanceStatus {
  case status {
    Starting -> sql.Starting
    Running -> sql.Running
    Draining -> sql.Draining
    Stopped -> sql.Stopped
    // The `instance_status` Postgres enum's `failed` value was renamed
    // to `crashed` (migration 20260913170630) purely to avoid
    // colliding with `release_status.failed` in squirrel's generated
    // Gleam - see that migration's own comment. `Failed` stays the
    // name at this module's own API boundary; nothing outside this
    // function needs to know the on-disk label changed.
    Failed -> sql.Crashed
  }
}

fn from_sql_status(status: sql.InstanceStatus) -> InstanceStatus {
  case status {
    sql.Starting -> Starting
    sql.Running -> Running
    sql.Draining -> Draining
    sql.Stopped -> Stopped
    sql.Crashed -> Failed
  }
}

fn from_create_row(row: sql.CreateInstanceRow) -> Instance {
  Instance(
    InstanceId(row.id),
    ids.PlacementId(row.placement_id),
    ids.NodeId(row.node_id),
    ids.ReleaseId(row.release_id),
    from_sql_status(row.status),
    row.started_at,
  )
}

fn from_update_row(row: sql.UpdateInstanceStatusRow) -> Instance {
  Instance(
    InstanceId(row.id),
    ids.PlacementId(row.placement_id),
    ids.NodeId(row.node_id),
    ids.ReleaseId(row.release_id),
    from_sql_status(row.status),
    row.started_at,
  )
}

fn from_update_release_row(row: sql.UpdateInstanceReleaseRow) -> Instance {
  Instance(
    InstanceId(row.id),
    ids.PlacementId(row.placement_id),
    ids.NodeId(row.node_id),
    ids.ReleaseId(row.release_id),
    from_sql_status(row.status),
    row.started_at,
  )
}

fn from_get_row(row: sql.GetInstanceByIdRow) -> Instance {
  Instance(
    InstanceId(row.id),
    ids.PlacementId(row.placement_id),
    ids.NodeId(row.node_id),
    ids.ReleaseId(row.release_id),
    from_sql_status(row.status),
    row.started_at,
  )
}

fn from_list_row(row: sql.ListInstancesForPlacementRow) -> Instance {
  Instance(
    InstanceId(row.id),
    ids.PlacementId(row.placement_id),
    ids.NodeId(row.node_id),
    ids.ReleaseId(row.release_id),
    from_sql_status(row.status),
    row.started_at,
  )
}
