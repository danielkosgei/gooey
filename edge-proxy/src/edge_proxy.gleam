//// The edge proxy (docs/edge-tls.md): terminates TLS for app domains
//// with a certificate chosen per SNI name, answers ACME HTTP-01
//// challenges and redirects everything else on plain HTTP to HTTPS, and
//// forwards each request to one running instance of the app.
////
//// Certificates come from the control plane, which obtains and renews
//// them: the edge subscribes to its gateway over distributed Erlang, so
//// it must run as a distributed node sharing the control plane's cookie
//// (`ERL_FLAGS="-name edge@<host> -setcookie <cookie>"`).

import envoy
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub type Config {
  Config(
    https_port: Int,
    http_port: Int,
    /// Control-plane nodes to subscribe to, tried in turn
    /// (`control@10.100.0.1`).
    control_plane_nodes: List(String),
    /// Where the Prometheus metrics are served (loopback only); `None`:
    /// not served.
    metrics_port: Option(Int),
    /// How long a draining target may keep upgraded connections before
    /// they're closed with 1001 "going away".
    drain_timeout_ms: Int,
    /// An upgraded connection silent this long is closed.
    upgrade_idle_ms: Int,
    /// How long to wait for an instance's response head.
    upstream_timeout_ms: Int,
    /// What `Retry-After` says when an app has no ready target.
    retry_after_seconds: Int,
    /// Signs the reconnect-affinity cookie; shared by all edges so a
    /// cookie works on whichever one a reconnect lands on.
    affinity_secret: Option(String),
    /// Failover and timeout settings that were set in the environment, as
    /// `#(name, value)` (see `tunables`); the rest keep their defaults.
    tuning: List(#(String, Int)),
  )
}

/// The settings of docs/edge-failover.md §Configuration, by environment
/// variable: name, and the setting it sets (`edge_proxy_config`).
const tunables = [
  #("GOOEY_EDGE_CONNECT_TIMEOUT_MS", "upstream_connect_timeout_ms"),
  #("GOOEY_EDGE_BREAKER_FAILURES", "breaker_failures"),
  #("GOOEY_EDGE_BREAKER_SUCCESSES", "breaker_successes"),
  #("GOOEY_EDGE_BREAKER_COOLDOWN_MS", "breaker_cooldown_ms"),
  #("GOOEY_EDGE_BREAKER_MAX_COOLDOWN_MS", "breaker_max_cooldown_ms"),
  #("GOOEY_EDGE_PROBE_INTERVAL_MS", "probe_interval_ms"),
  #("GOOEY_EDGE_PROBE_TIMEOUT_MS", "probe_timeout_ms"),
  #("GOOEY_EDGE_MAX_ATTEMPTS", "max_attempts"),
  #("GOOEY_EDGE_RETRY_BUDGET_PERCENT", "retry_budget_percent"),
  #("GOOEY_EDGE_RETRY_BUDGET_MIN", "retry_budget_min"),
  #("GOOEY_EDGE_BODY_BUFFER_LIMIT", "body_buffer_limit"),
  #("GOOEY_EDGE_SLOW_START_MS", "slow_start_ms"),
]

/// `GOOEY_EDGE_HTTPS_PORT` (443), `GOOEY_EDGE_HTTP_PORT` (80),
/// `GOOEY_CONTROL_PLANE_NODES` (comma-separated), `GOOEY_EDGE_METRICS_PORT`
/// (unset: off), `GOOEY_EDGE_DRAIN_TIMEOUT_MS` (300000),
/// `GOOEY_EDGE_UPGRADE_IDLE_MS` (600000), `GOOEY_EDGE_UPSTREAM_TIMEOUT_MS`
/// (60000), `GOOEY_EDGE_RETRY_AFTER_SECONDS` (5),
/// `GOOEY_EDGE_AFFINITY_SECRET` (random per edge when unset), and the
/// failover settings listed in `tunables` (docs/edge-failover.md).
pub fn config_from_env() -> Config {
  Config(
    https_port: int_env("GOOEY_EDGE_HTTPS_PORT", 443),
    http_port: int_env("GOOEY_EDGE_HTTP_PORT", 80),
    control_plane_nodes: envoy.get("GOOEY_CONTROL_PLANE_NODES")
      |> result.unwrap("")
      |> string.split(",")
      |> list.map(string.trim)
      |> list.filter(fn(node) { node != "" }),
    metrics_port: envoy.get("GOOEY_EDGE_METRICS_PORT")
      |> result.try(int.parse)
      |> option.from_result,
    drain_timeout_ms: int_env("GOOEY_EDGE_DRAIN_TIMEOUT_MS", 300_000),
    upgrade_idle_ms: int_env("GOOEY_EDGE_UPGRADE_IDLE_MS", 600_000),
    upstream_timeout_ms: int_env("GOOEY_EDGE_UPSTREAM_TIMEOUT_MS", 60_000),
    retry_after_seconds: int_env("GOOEY_EDGE_RETRY_AFTER_SECONDS", 5),
    affinity_secret: envoy.get("GOOEY_EDGE_AFFINITY_SECRET")
      |> option.from_result,
    tuning: list.filter_map(tunables, fn(t) {
      case envoy.get(t.0) |> result.try(int.parse) {
        Ok(value) -> Ok(#(t.1, value))
        Error(Nil) -> Error(Nil)
      }
    }),
  )
}

pub fn main() -> Nil {
  let config = config_from_env()
  case start(config) {
    Ok(_) -> process.sleep_forever()
    Error(reason) ->
      panic as { "edge proxy failed to start: " <> string.inspect(reason) }
  }
}

/// Starts the whole edge (store, subscription, both listeners) under one
/// supervisor, linked to the caller.
pub fn start(config: Config) -> Result(process.Pid, Dynamic) {
  start_sup(config)
}

/// The HTTPS port actually bound - what was asked for, or the OS's
/// choice for port 0.
@external(erlang, "edge_proxy_ffi", "https_port")
pub fn bound_https_port() -> Int

/// The HTTP port actually bound.
@external(erlang, "edge_proxy_ffi", "http_port")
pub fn bound_http_port() -> Int

/// The metrics port actually bound (when configured).
@external(erlang, "edge_proxy_ffi", "metrics_port")
pub fn bound_metrics_port() -> Int

fn int_env(name: String, default: Int) -> Int {
  envoy.get(name) |> result.try(int.parse) |> result.unwrap(default)
}

@external(erlang, "edge_proxy_ffi", "start_sup")
fn start_sup(config: Config) -> Result(process.Pid, Dynamic)
