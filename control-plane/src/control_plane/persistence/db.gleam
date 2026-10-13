//// Connection/pool configuration for the persistence layer. Reads
//// `DATABASE_URL` (see `docker-compose.yml` and the root README for local
//// setup) - there is deliberately no code-level default connection
//// string, so a missing/misconfigured environment fails loudly at
//// startup rather than silently pointing at the wrong database.

import envoy
import gleam/erlang/process
import gleam/int
import gleam/otp/actor
import gleam/otp/supervision
import pog

/// Default pool size. This is a placeholder, not a load-tested number -
/// override with `DATABASE_POOL_SIZE` once there's real traffic to size
/// against (see docs/data-model.md gotcha: "connection pool sizing").
const default_pool_size = 10

/// Build a `pog.Config` from the environment. `pool_name` must be created
/// once at startup with `process.new_name` and threaded through, never
/// regenerated per call (see `gleam/erlang/process.new_name`'s own
/// warning about dynamic atom creation).
pub fn config_from_env(pool_name: process.Name(pog.Message)) -> pog.Config {
  let url = case envoy.get("DATABASE_URL") {
    Ok(url) -> url
    Error(_) ->
      panic as "DATABASE_URL is not set - see the root README for local setup"
  }

  let assert Ok(config) = pog.url_config(pool_name, url)
    as "DATABASE_URL is not a valid postgres connection string"

  let pool_size = case envoy.get("DATABASE_POOL_SIZE") {
    Ok(raw) ->
      case int.parse(raw) {
        Ok(size) -> size
        Error(_) -> default_pool_size
      }
    Error(_) -> default_pool_size
  }

  pog.pool_size(config, pool_size)
}

/// A `ChildSpecification` for the top-level supervisor to supervise the
/// connection pool.
pub fn supervised(
  pool_name: process.Name(pog.Message),
) -> supervision.ChildSpecification(pog.Connection) {
  config_from_env(pool_name) |> pog.supervised()
}

/// Start a connection pool directly, outside of the supervision tree.
/// Intended for tests and one-off scripts; application code should go
/// through `supervised` instead.
pub fn connect(
  pool_name: process.Name(pog.Message),
) -> Result(pog.Connection, actor.StartError) {
  start(config_from_env(pool_name))
}

/// Like `start`, but also returns the pool's process, for a caller that
/// starts a pool of its own for a short time - a test, a one-off command -
/// to `stop` it when done. (A pool is linked to whoever starts it, but a
/// normal exit of that process doesn't take it down: left alone it keeps its
/// connections open until the VM exits, and a test suite that starts one
/// per test runs Postgres out of connections.)
pub fn start_stoppable(
  config: pog.Config,
) -> Result(#(pog.Connection, process.Pid), actor.StartError) {
  case pog.start(config) {
    Ok(started) -> Ok(#(started.data, started.pid))
    Error(error) -> Error(error)
  }
}

/// Stops a pool started with `start_stoppable`, closing its connections.
pub fn stop(pool: process.Pid) -> Nil {
  // Unlinked first: it is linked to the process that started it, and a kill
  // would otherwise be passed on to that process.
  process.unlink(pool)
  process.kill(pool)
}

/// Like `connect`, but takes an explicit `pog.Config` instead of building
/// one from the environment - lets a caller (e.g. tests wanting a smaller
/// pool than `DATABASE_POOL_SIZE`) start from `config_from_env` and tweak
/// it with `pog.pool_size`/etc. before starting.
pub fn start(config: pog.Config) -> Result(pog.Connection, actor.StartError) {
  case pog.start(config) {
    Ok(started) -> Ok(started.data)
    Error(error) -> Error(error)
  }
}
