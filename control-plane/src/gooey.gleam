import control_plane/clustering
import control_plane/observe/http as observe_http
import control_plane/supervisor
import gleam/erlang/process

/// Boots the control plane's top-level supervisor and blocks forever,
/// letting the supervision tree keep the process alive.
pub fn main() -> Nil {
  let db_pool_name = process.new_name("control_plane_db")
  let clustering_names =
    clustering.Names(
      db_pool: db_pool_name,
      node_factory: process.new_name("control_plane_node_factory"),
      manager: process.new_name("control_plane_cluster_manager"),
    )
  let cert_scheduler_name = process.new_name("control_plane_cert_scheduler")
  let assert Ok(_started) =
    supervisor.start(
      db_pool_name,
      clustering_names,
      cert_scheduler_name,
      process.new_name("control_plane_observe_watch"),
      observe_http.config_from_env(),
    )
  process.sleep_forever()
}
