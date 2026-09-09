import control_plane/supervisor
import gleam/erlang/process

/// Boots the control plane's top-level supervisor and blocks forever,
/// letting the supervision tree keep the process alive.
pub fn main() -> Nil {
  let db_pool_name = process.new_name("control_plane_db")
  let assert Ok(_started) = supervisor.start(db_pool_name)
  process.sleep_forever()
}
