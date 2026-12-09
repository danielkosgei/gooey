//// Runs the observability query API (`observe/query`) over HTTP, as a
//// supervised child of the control plane.
////
//// The listener is cowboy (`control_plane_observe_http.erl`). It binds to
//// 127.0.0.1 by default: the API has no authentication yet, so it is not
//// exposed beyond the host unless the operator says so with
//// `CONTROL_PLANE_OBSERVE_BIND`. Port: `CONTROL_PLANE_OBSERVE_PORT`, 4600 by
//// default.
////
//// The same listener serves the WebSocket a watching UI subscribes to
//// (`/observe/vms/:vm/live`, fed by `observe/watch`), and the web UI itself
//// from `CONTROL_PLANE_WEB_ROOT` when that names a directory (the built
//// `web/dist`): one origin, so the UI needs no cross-origin access.

import control_plane/observe/watch
import envoy
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import pog

pub type Config {
  Config(bind: String, port: Int, web_root: Option(String))
}

pub const default_bind = "127.0.0.1"

pub const default_port = 4600

pub fn config_from_env() -> Config {
  let bind = case envoy.get("CONTROL_PLANE_OBSERVE_BIND") {
    Ok(value) if value != "" -> value
    _ -> default_bind
  }
  let port =
    envoy.get("CONTROL_PLANE_OBSERVE_PORT")
    |> result.try(int.parse)
    |> result.unwrap(default_port)
  let web_root = case envoy.get("CONTROL_PLANE_WEB_ROOT") {
    Ok(value) if value != "" -> Some(value)
    _ -> None
  }
  Config(bind:, port:, web_root:)
}

/// The listener, kept up by the supervisor. If it cannot bind (the port is
/// taken), the child fails to start and the supervisor reports that, rather
/// than the control plane running without its query API.
pub fn supervised(
  db: pog.Connection,
  watch: Subject(watch.Message),
  config: Config,
) -> supervision.ChildSpecification(Subject(Nil)) {
  supervision.worker(fn() { start(db, watch, config) })
}

pub fn start(
  db: pog.Connection,
  watch: Subject(watch.Message),
  config: Config,
) -> actor.StartResult(Subject(Nil)) {
  actor.new_with_initialiser(5000, fn(self) {
    case listen(db, watch, config) {
      Ok(#(_owner, port)) -> {
        io.println(
          "observe: query API listening on "
          <> config.bind
          <> ":"
          <> int.to_string(port),
        )
        actor.initialised(Nil)
        |> actor.returning(self)
        |> Ok
      }
      Error(reason) -> Error(reason)
    }
  })
  |> actor.on_message(fn(state, _message: Nil) { actor.continue(state) })
  |> actor.start
}

/// Binds the listener and returns its owner process and the port it got
/// (the one asked for, or an ephemeral one for port 0). Stopping the owner
/// stops the listener; requests are answered by `observe/query`, from the
/// Erlang side.
pub fn listen(
  db: pog.Connection,
  watch: Subject(watch.Message),
  config: Config,
) -> Result(#(Dynamic, Int), String) {
  start_listener(config.bind, config.port, db, watch, config.web_root)
  |> result.map_error(fn(reason) {
    "observe: could not listen on "
    <> config.bind
    <> ":"
    <> int.to_string(config.port)
    <> ": "
    <> reason
  })
}

@external(erlang, "control_plane_observe_http", "start")
fn start_listener(
  bind: String,
  port: Int,
  db: pog.Connection,
  watch: Subject(watch.Message),
  web_root: Option(String),
) -> Result(#(Dynamic, Int), String)
