//// What the edge's routing view is built from (`control_plane/edge/routing`):
//// the hosts attached to apps, and the live instances of those apps.

import control_plane/edge/routing.{type DomainRoute, type Instance}
import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/instances
import control_plane/persistence/sql
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import pog
import youid/uuid

/// Every host that routes to an app, and every starting, running or
/// draining instance of those apps.
pub fn load(
  db: pog.Connection,
) -> Result(#(List(DomainRoute), List(Instance)), PersistenceError) {
  use domains <- result.try(
    sql.list_routable_domains(db)
    |> result.map_error(error.from_query_error),
  )
  use live <- result.try(
    sql.list_routable_instances(db)
    |> result.map_error(error.from_query_error),
  )
  Ok(#(
    list.filter_map(domains.rows, fn(row) {
      case row.app_id {
        Some(app_id) ->
          Ok(routing.DomainRoute(
            row.domain,
            uuid.to_string(app_id),
            row.target_port,
          ))
        None -> Error(Nil)
      }
    }),
    list.map(live.rows, fn(row) {
      routing.Instance(
        app_id: uuid.to_string(row.app_id),
        id: uuid.to_string(row.instance_id),
        node_id: uuid.to_string(row.node_id),
        mesh_ip: row.mesh_ip,
        status: instance_status(row.status),
        release: row.release_version,
        node_health: node_health(row.node_health, row.node_decommissioned_at),
      )
    }),
  ))
}

fn instance_status(status: sql.InstanceStatus) -> instances.InstanceStatus {
  case status {
    sql.Starting -> instances.Starting
    sql.Running -> instances.Running
    sql.Draining -> instances.Draining
    sql.Stopped -> instances.Stopped
    sql.Crashed -> instances.Failed
  }
}

/// A node is unhealthy if it is unreachable (whatever else is true of it);
/// otherwise draining if it has been marked degraded - the operator's way of
/// saying "stop sending it new work" - or decommissioned; otherwise healthy.
fn node_health(
  health: sql.NodeHealthStatus,
  decommissioned_at: option.Option(a),
) -> routing.NodeHealth {
  case health, decommissioned_at {
    sql.Unreachable, _ -> routing.NodeUnhealthy
    _, Some(_) -> routing.NodeDraining
    sql.Degraded, None -> routing.NodeDraining
    sql.Healthy, None -> routing.NodeHealthy
  }
}
