//// HTTPS for app domains (docs/edge-tls.md): the control plane's half of
//// it - obtaining and renewing certificates (`certs/issuer`,
//// `certs/scheduler`). What reaches the edges is `edge/gateway`'s job; the
//// edges themselves are `edge-proxy/`.
////
//// Off unless `GOOEY_CERT_SEAL_KEY` is set (see `certs/config`).

import control_plane/certs/config
import control_plane/certs/scheduler
import gleam/erlang/process
import gleam/otp/static_supervisor.{type Builder} as supervisor
import gleam/otp/supervision
import pog

/// Adds the renewal scheduler to `builder` when certificates are
/// configured; leaves `builder` alone (and says why) when they aren't.
pub fn add_to(
  builder: Builder,
  db_pool: process.Name(pog.Message),
  scheduler_name: process.Name(scheduler.Message),
) -> Builder {
  case config.from_env() {
    Error(config.Disabled) -> builder
    Error(config.Invalid(reason)) -> {
      log_error("certificates disabled: " <> reason)
      builder
    }
    Ok(config) ->
      supervisor.add(
        builder,
        supervision.worker(fn() {
          scheduler.start(db_pool, config, scheduler_name)
        }),
      )
  }
}

@external(erlang, "control_plane_certs_glue", "log_error")
fn log_error(message: String) -> Nil
