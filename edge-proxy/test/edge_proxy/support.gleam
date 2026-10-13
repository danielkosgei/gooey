//// Shared setup for the edge's socket tests: a whole edge on ephemeral
//// ports, fake apps that say which app and instance answered, and clients
//// for HTTP/1.1, HTTP/2 and WebSocket - see edge_proxy_test_ffi.erl.

import gleam/bit_array
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type TargetState {
  Starting
  Ready
  Draining
  Unhealthy
}

/// A routing-table target, exactly as the control plane sends it
/// (`{target, Id, Node, Host, Port, State, Release}`).
pub type Target {
  Target(
    id: String,
    node: String,
    host: String,
    port: Int,
    state: TargetState,
    release: Int,
  )
}

pub type Ports {
  Ports(https: Int, http: Int, metrics: Int)
}

/// A fake app instance (see `app_target`).
pub type App

pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: String)
}

/// Request options for `get`.
pub type Opt {
  Http2
  Header(String, String)
  Method(String)
  Body(String)
}

pub const epoch = 1000

/// Runs `body` against a fresh edge, then stops it.
pub fn with_edge(config: List(#(String, Int)), body: fn(Ports) -> Nil) -> Nil {
  let sup = start_edge(config)
  let #(https, http, metrics) = edge_ports()
  body(Ports(https:, http:, metrics:))
  stop_edge(sup)
}

/// A self-signed certificate for `name`, installed on the edge.
pub fn cert(name: String) -> BitArray {
  let #(chain, key, leaf) = certificate(name)
  let assert Ok(Nil) = put_cert(name, chain, key)
  leaf
}

/// Starts a fake app instance and returns the target for it.
pub fn app_target(
  app: String,
  instance: String,
  state: TargetState,
  release: Int,
) -> #(Target, App) {
  let #(host, port, handle) = start_app(app, instance)
  #(Target(instance, "node-1", host, port, state, release), handle)
}

/// Installs a full routing snapshot: `hosts` and their route groups
/// (`#(app, port, seq, targets)`).
pub fn install(
  hosts: List(#(String, String, Int)),
  groups: List(#(String, Int, Int, List(Target))),
) -> Nil {
  push_routes(epoch, hosts, groups)
}

/// A request through the edge: TLS with server name `host`, `Host: host`.
pub fn get(
  ports: Ports,
  host: String,
  path: String,
  options: List(Opt),
) -> Result(Response, String) {
  get_as(ports, Some(host), host, path, options)
}

/// A request with its TLS server name and `Host` given separately.
pub fn get_as(
  ports: Ports,
  sni: Option(String),
  host: String,
  path: String,
  options: List(Opt),
) -> Result(Response, String) {
  let pairs =
    list.map(options, fn(o) {
      case o {
        Http2 -> #("protocol", "http2")
        Header(n, v) -> #("header", n <> "\u{0}" <> v)
        Method(m) -> #("method", m)
        Body(b) -> #("body", b)
      }
    })
  let sni_term = case sni {
    Some(name) -> sni_some(name)
    None -> sni_none()
  }
  case ffi_get(ports.https, sni_term, host, path, pairs, 10_000) {
    Ok(#(status, headers, body)) -> Ok(Response(status, headers, text(body)))
    Error(e) -> Error(e)
  }
}

pub fn header(response: Response, name: String) -> Result(String, Nil) {
  list.key_find(response.headers, name)
}

pub fn text(bits: BitArray) -> String {
  case bit_array.to_string(bits) {
    Ok(s) -> s
    Error(Nil) -> "<binary>"
  }
}

pub type SniTerm

@external(erlang, "edge_proxy_test_ffi", "sni_some")
fn sni_some(name: String) -> SniTerm

@external(erlang, "edge_proxy_test_ffi", "sni_none")
fn sni_none() -> SniTerm

@external(erlang, "edge_proxy_test_ffi", "get")
fn ffi_get(
  port: Int,
  sni: SniTerm,
  host: String,
  path: String,
  options: List(#(String, String)),
  timeout: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "edge_proxy_test_ffi", "start_edge")
pub fn start_edge(config: List(#(String, Int))) -> Pid

@external(erlang, "edge_proxy_test_ffi", "stop_edge")
pub fn stop_edge(sup: Pid) -> Nil

@external(erlang, "edge_proxy_test_ffi", "edge_ports")
fn edge_ports() -> #(Int, Int, Int)

@external(erlang, "edge_proxy_test_ffi", "certificate")
pub fn certificate(name: String) -> #(String, BitArray, BitArray)

@external(erlang, "edge_proxy_test_ffi", "put_cert")
pub fn put_cert(domain: String, chain: String, key: BitArray) -> Result(Nil, a)

@external(erlang, "edge_proxy_test_ffi", "start_app")
fn start_app(app: String, instance: String) -> #(String, Int, App)

@external(erlang, "edge_proxy_test_ffi", "stop_app")
pub fn stop_app(app: App) -> Nil

@external(erlang, "edge_proxy_test_ffi", "app_connections")
pub fn app_connections(app: App) -> Int

@external(erlang, "edge_proxy_test_ffi", "app_requests")
pub fn app_requests(app: App) -> Int

@external(erlang, "edge_proxy_test_ffi", "install")
fn push_routes(
  epoch: Int,
  hosts: List(#(String, String, Int)),
  groups: List(#(String, Int, Int, List(Target))),
) -> Nil

@external(erlang, "edge_proxy_test_ffi", "install_group")
pub fn push_group(
  epoch: Int,
  app: String,
  port: Int,
  seq: Int,
  targets: List(Target),
) -> Nil

@external(erlang, "edge_proxy_test_ffi", "sleep_until")
pub fn wait_until(check: fn() -> Bool, ms: Int) -> Bool
