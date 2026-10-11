//// HTTPS for app domains (docs/edge-tls.md): the control plane's half of
//// it - obtaining and renewing certificates (`certs/issuer`,
//// `certs/scheduler`) and telling the edge proxies about them
//// (`certs/gateway`). The edges themselves are `edge-proxy/`.
////
//// Off unless `GOOEY_CERT_SEAL_KEY` is set (see `certs/config`).

import control_plane/certs/config
import control_plane/certs/gateway
import control_plane/certs/scheduler
import gleam/erlang/process
import gleam/otp/static_supervisor.{type Builder} as supervisor
import gleam/otp/supervision
import pog

/// How often the gateway re-reads the stored certificates for changes
/// made elsewhere (another control-plane node, the CLI).
const gateway_resync_ms = 30_000

/// Adds the certificate subsystem to `builder` when it is configured;
/// leaves `builder` alone (and says why) when it isn't.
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
      builder
      |> supervisor.add(
        supervision.worker(fn() {
          gateway.start(gateway.Deps(
            db_pool:,
            seal_key: config.seal_key,
            upstream: gateway.guest_upstream,
            resync_ms: gateway_resync_ms,
          ))
        }),
      )
      |> supervisor.add(
        supervision.worker(fn() {
          scheduler.start(db_pool, config, scheduler_name)
        }),
      )
  }
}

@external(erlang, "control_plane_certs_glue", "log_error")
fn log_error(message: String) -> Nil
