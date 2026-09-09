//// Shared helper for clustering tests: `node_connector`'s
//// `handle_connect` always calls `erlang:set_cookie/2` before trying to
//// connect (real or fake), and `set_cookie` itself requires the *local*
//// node to be distributed - so any test that starts a real connector
//// (directly, or indirectly via the cluster manager) needs this first.

import gleam/erlang/atom.{type Atom}

@external(erlang, "erlang", "is_alive")
fn erlang_is_alive() -> Bool

@external(erlang, "net_kernel", "start")
fn net_kernel_start(args: List(Atom)) -> Result(Nil, Nil)

pub fn ensure_test_node_alive() -> Nil {
  case erlang_is_alive() {
    True -> Nil
    False -> {
      let _ =
        net_kernel_start([
          atom.create("gooey_control_plane_test"),
          atom.create("shortnames"),
        ])
      Nil
    }
  }
}
