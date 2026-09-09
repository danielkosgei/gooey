//// The control plane's top-level OTP supervisor. It wires together the
//// child subsystems below and is itself started from `gooey.main`.

import control_plane/api
import control_plane/build
import control_plane/clustering
import control_plane/persistence/db
import control_plane/scheduling
import gleam/erlang/process
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor} as supervisor
import pog

/// `OneForOne`: today each subsystem is an isolated no-op placeholder, so a
/// crash in one has no reason to affect the others. Revisit this choice
/// (e.g. `RestForOne` if scheduling comes to depend on clustering state
/// being up) once these subsystems have real behaviour and dependencies
/// between them.
///
/// `db_pool_name` must be created once at startup with `process.new_name`
/// (see `gooey.main`) and passed in rather than generated here, since a
/// supervisor can restart this tree and `process.new_name` must not be
/// called dynamically.
pub fn start(
  db_pool_name: process.Name(pog.Message),
) -> actor.StartResult(Supervisor) {
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(db.supervised(db_pool_name))
  |> supervisor.add(clustering.supervised())
  |> supervisor.add(scheduling.supervised())
  |> supervisor.add(build.supervised())
  |> supervisor.add(api.supervised())
  |> supervisor.start
}
