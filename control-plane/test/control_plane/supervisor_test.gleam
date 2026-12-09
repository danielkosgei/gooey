import control_plane/clustering
import control_plane/observe/http as observe_http
import control_plane/supervisor
import gleam/erlang/process
import gleam/option.{None}

pub fn starts_test() {
  let db_pool_name = process.new_name("supervisor_test_db")
  let clustering_names =
    clustering.Names(
      db_pool: db_pool_name,
      node_factory: process.new_name("supervisor_test_node_factory"),
      manager: process.new_name("supervisor_test_cluster_manager"),
    )
  let assert Ok(started) =
    supervisor.start(
      db_pool_name,
      clustering_names,
      process.new_name("supervisor_test_cert_scheduler"),
      process.new_name("supervisor_test_observe_watch"),
      // Port 0: an ephemeral port, so tests never collide with a running
      // control plane on the default one.
      observe_http.Config(bind: "127.0.0.1", port: 0, web_root: None),
    )
  process.send_exit(started.pid)
}
