//// Typed CRUD for nodes, wrapping the squirrel-generated queries in
//// `sql.gleam` with opaque IDs and `PersistenceError`.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type NodeId, type RegionId, NodeId}
import control_plane/persistence/sql
import gleam/list
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog

pub type HealthStatus {
  Healthy
  Degraded
  Unreachable
}

pub type Node {
  Node(
    id: NodeId,
    region_id: RegionId,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: HealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    /// Per-node, not global: a leaked cookie only exposes this one node's
    /// connection, not the whole fleet's. See docs/clustering.md.
    dist_cookie: String,
  )
}

pub fn create(
  db: pog.Connection,
  region_id: RegionId,
  hostname: String,
  erlang_node_name: String,
  mesh_public_key: String,
  mesh_ip: String,
  agent_version: String,
  cpu_millicores: Int,
  memory_mb: Int,
  dist_cookie: String,
) -> Result(Node, PersistenceError) {
  case
    sql.create_node(
      db,
      region_id.uuid,
      hostname,
      erlang_node_name,
      mesh_public_key,
      mesh_ip,
      agent_version,
      cpu_millicores,
      memory_mb,
      dist_cookie,
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(from_create_row(row))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: NodeId,
) -> Result(Node, PersistenceError) {
  case sql.get_node_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) -> Ok(from_get_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_for_region(
  db: pog.Connection,
  region_id: RegionId,
) -> Result(List(Node), PersistenceError) {
  case sql.list_nodes_for_region(db, region_id.uuid) {
    Ok(pog.Returned(_, rows)) -> Ok(list.map(rows, from_list_row))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Every registered, non-decommissioned node, regardless of region. Used
/// by the clustering subsystem to reconcile its connections against the
/// full fleet (see docs/clustering.md).
pub fn list_all(db: pog.Connection) -> Result(List(Node), PersistenceError) {
  case sql.list_all_nodes(db) {
    Ok(pog.Returned(_, rows)) -> Ok(list.map(rows, from_list_all_row))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn update_health(
  db: pog.Connection,
  id: NodeId,
  health_status: HealthStatus,
) -> Result(Node, PersistenceError) {
  case sql.update_node_health(db, id.uuid, to_sql_health(health_status)) {
    Ok(pog.Returned(_, [row])) -> Ok(from_update_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn to_sql_health(health_status: HealthStatus) -> sql.NodeHealthStatus {
  case health_status {
    Healthy -> sql.Healthy
    Degraded -> sql.Degraded
    Unreachable -> sql.Unreachable
  }
}

fn from_sql_health(health_status: sql.NodeHealthStatus) -> HealthStatus {
  case health_status {
    sql.Healthy -> Healthy
    sql.Degraded -> Degraded
    sql.Unreachable -> Unreachable
  }
}

fn from_create_row(row: sql.CreateNodeRow) -> Node {
  Node(
    NodeId(row.id),
    ids.RegionId(row.region_id),
    row.hostname,
    row.erlang_node_name,
    row.mesh_public_key,
    row.mesh_ip,
    row.agent_version,
    row.cpu_millicores,
    row.memory_mb,
    from_sql_health(row.health_status),
    row.last_heartbeat_at,
    row.decommissioned_at,
    row.created_at,
    row.dist_cookie,
  )
}

fn from_get_row(row: sql.GetNodeByIdRow) -> Node {
  Node(
    NodeId(row.id),
    ids.RegionId(row.region_id),
    row.hostname,
    row.erlang_node_name,
    row.mesh_public_key,
    row.mesh_ip,
    row.agent_version,
    row.cpu_millicores,
    row.memory_mb,
    from_sql_health(row.health_status),
    row.last_heartbeat_at,
    row.decommissioned_at,
    row.created_at,
    row.dist_cookie,
  )
}

fn from_list_row(row: sql.ListNodesForRegionRow) -> Node {
  Node(
    NodeId(row.id),
    ids.RegionId(row.region_id),
    row.hostname,
    row.erlang_node_name,
    row.mesh_public_key,
    row.mesh_ip,
    row.agent_version,
    row.cpu_millicores,
    row.memory_mb,
    from_sql_health(row.health_status),
    row.last_heartbeat_at,
    row.decommissioned_at,
    row.created_at,
    row.dist_cookie,
  )
}

fn from_list_all_row(row: sql.ListAllNodesRow) -> Node {
  Node(
    NodeId(row.id),
    ids.RegionId(row.region_id),
    row.hostname,
    row.erlang_node_name,
    row.mesh_public_key,
    row.mesh_ip,
    row.agent_version,
    row.cpu_millicores,
    row.memory_mb,
    from_sql_health(row.health_status),
    row.last_heartbeat_at,
    row.decommissioned_at,
    row.created_at,
    row.dist_cookie,
  )
}

fn from_update_row(row: sql.UpdateNodeHealthRow) -> Node {
  Node(
    NodeId(row.id),
    ids.RegionId(row.region_id),
    row.hostname,
    row.erlang_node_name,
    row.mesh_public_key,
    row.mesh_ip,
    row.agent_version,
    row.cpu_millicores,
    row.memory_mb,
    from_sql_health(row.health_status),
    row.last_heartbeat_at,
    row.decommissioned_at,
    row.created_at,
    row.dist_cookie,
  )
}
