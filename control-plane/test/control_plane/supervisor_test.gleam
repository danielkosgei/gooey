import control_plane/supervisor
import gleam/erlang/process

pub fn starts_test() {
  let db_pool_name = process.new_name("supervisor_test_db")
  let assert Ok(started) = supervisor.start(db_pool_name)
  process.send_exit(started.pid)
}
