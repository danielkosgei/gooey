//// The control plane's top-level OTP supervisor. It wires together the
//// child subsystems below and is itself started from `gooey.main`.

import control_plane/api
import control_plane/build
import control_plane/certs
import control_plane/certs/scheduler as cert_scheduler
import control_plane/clustering
import control_plane/clustering/health
import control_plane/deploy
import control_plane/deploy/node_agent_client
import control_plane/edge
import control_plane/observe/collector as observe_collector
import control_plane/observe/http as observe_http
import control_plane/observe/watch as observe_watch
import control_plane/persistence/db
import control_plane/scheduling
import gleam/erlang/process
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor} as supervisor
import pog

/// `OneForOne`: scheduling/build/api are today isolated no-op
/// placeholders, so a crash in one has no reason to affect the others.
/// clustering now has real behaviour (§docs/clustering.md) but is still
/// independent of the others - nothing yet depends on the node
/// connections being up to do its own job. Revisit (e.g. `RestForOne`)
/// once that stops being true.
///
/// `certs` (HTTPS for app domains) only joins when it is configured -
/// see `certs.add_to`.
///
/// `db_pool_name`, `clustering_names` and `cert_scheduler_name` must be
/// created once at startup
/// with `process.new_name` (see `gooey.main`) and passed in rather than
/// generated here, since a supervisor can restart this tree and
/// `process.new_name` must not be called dynamically.
///
/// `observe_http` is where the observability query API listens (see
/// `observe/http`); it is a parameter so tests can take an ephemeral port.
/// `observe_watch_name`, like the other names, is created once at startup:
/// the API's WebSocket connections reach the watch actor by it.
pub fn start(
  db_pool_name: process.Name(pog.Message),
  clustering_names: clustering.Names,
  cert_scheduler_name: process.Name(cert_scheduler.Message),
  observe_watch_name: process.Name(observe_watch.Message),
  observe_http: observe_http.Config,
) -> actor.StartResult(Supervisor) {
  let node_agent = fn(mesh_ip) {
    node_agent_client.client(mesh_ip, deploy.node_agent_port)
  }
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(db.supervised(db_pool_name))
  |> supervisor.add(clustering.supervised(clustering_names))
  |> supervisor.add(health.supervised(db_pool_name, clustering_names.manager))
  |> supervisor.add(observe_collector.supervised(
    pog.named_connection(db_pool_name),
    node_agent,
  ))
  |> supervisor.add(observe_watch.supervised(
    observe_watch_name,
    pog.named_connection(db_pool_name),
    node_agent,
  ))
  |> supervisor.add(observe_http.supervised(
    pog.named_connection(db_pool_name),
    observe_watch.named(observe_watch_name),
    observe_http,
  ))
  |> supervisor.add(scheduling.supervised())
  |> supervisor.add(build.supervised())
  |> supervisor.add(api.supervised())
  |> edge.add_to(db_pool_name)
  |> certs.add_to(db_pool_name, cert_scheduler_name)
  |> supervisor.start
}
