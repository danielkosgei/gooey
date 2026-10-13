//// The control plane's side of the edge proxies (`edge-proxy/`): the
//// gateway they subscribe to for certificates (`certs/`) and for the
//// routing table (docs/edge-routing.md). It runs whether or not certificate
//// issuance is configured - without a seal key it simply has no
//// certificates to push.

import control_plane/certs/config
import control_plane/edge/gateway
import control_plane/edge/routing
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/otp/static_supervisor.{type Builder} as supervisor
import gleam/otp/supervision
import pog

/// How often the gateway re-reads the database and resends every edge the
/// whole table: the safety net under the (instant) pushes.
const resync_ms = 30_000

pub fn add_to(builder: Builder, db_pool: process.Name(pog.Message)) -> Builder {
  supervisor.add(
    builder,
    supervision.worker(fn() {
      gateway.start(gateway.Deps(
        db_pool:,
        seal_key: case config.from_env() {
          Ok(c) -> Some(c.seal_key)
          Error(_) -> None
        },
        resolve: routing.guest_target,
        resync_ms:,
      ))
    }),
  )
}
