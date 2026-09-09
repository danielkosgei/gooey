import control_plane/supervisor
import gleam/erlang/process

pub fn starts_test() {
  let assert Ok(started) = supervisor.start()
  process.send_exit(started.pid)
}
