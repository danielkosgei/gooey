import control_plane/supervisor
import gleam/erlang/process

/// Boots the control plane's top-level supervisor and blocks forever,
/// letting the supervision tree keep the process alive.
pub fn main() -> Nil {
  let assert Ok(_started) = supervisor.start()
  process.sleep_forever()
}
