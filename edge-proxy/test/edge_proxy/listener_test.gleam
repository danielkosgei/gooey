//// The whole edge on real sockets (ephemeral ports): TLS with the
//// certificate chosen per SNI name, the plain-HTTP listener, forwarding
//// to an upstream app. The test plays the control-plane gateway.

import gleam/bit_array
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn a_request_is_forwarded_with_its_certificate_and_forwarding_headers_test() {
  use ports <- with_edge()
  let #(chain, key, leaf) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  let upstream = start_upstream()
  fake_gateway([#("shop.example.com", upstream)], [])

  let assert Ok(#(status, body, served, alpn)) =
    https_get(
      ports.https,
      Some("shop.example.com"),
      "shop.example.com",
      "/x?y=1",
    )

  assert status == 200
  assert body == "hello"
  assert served == leaf
  assert alpn == "http/1.1"
  let assert Ok(head) = upstream_request()
  assert string.starts_with(head, "GET /x?y=1 HTTP/1.1\r\n")
  assert string.contains(head, "X-Forwarded-For: 127.0.0.1\r\n")
  assert string.contains(head, "X-Forwarded-Proto: https\r\n")
  assert string.contains(head, "X-Forwarded-Host: shop.example.com\r\n")
  assert string.contains(head, "User-Agent: edge-test\r\n")
  // The client's own claim is dropped, not passed on.
  assert !string.contains(head, "6.6.6.6")
}

pub fn an_unknown_name_gets_the_default_certificate_and_421_test() {
  use ports <- with_edge()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  fake_gateway([#("other.example.com", start_upstream())], [])

  let assert Ok(#(status, _, served, _)) =
    https_get(ports.https, Some("other.example.com"), "other.example.com", "/")
  assert status == 421
  assert leaf_cn(served) == default_cn()
}

pub fn no_server_name_gets_the_default_certificate_and_421_test() {
  use ports <- with_edge()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)

  let assert Ok(#(status, _, served, _)) =
    https_get(ports.https, None, "shop.example.com", "/")
  assert status == 421
  assert leaf_cn(served) == default_cn()
}

pub fn a_host_other_than_the_server_name_is_misdirected_test() {
  use ports <- with_edge()
  let #(a_chain, a_key, _) = certificate("a.example.com")
  let #(b_chain, b_key, _) = certificate("b.example.com")
  let assert Ok(Nil) = put_cert("a.example.com", a_chain, a_key)
  let assert Ok(Nil) = put_cert("b.example.com", b_chain, b_key)
  fake_gateway([#("b.example.com", start_upstream())], [])

  // A's certificate, B's Host: not forwarded.
  let assert Ok(#(status, _, _, _)) =
    https_get(ports.https, Some("a.example.com"), "b.example.com", "/")
  assert status == 421
}

pub fn a_name_with_no_running_app_is_404_test() {
  use ports <- with_edge()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  fake_gateway([], [])

  let assert Ok(#(status, _, _, _)) =
    https_get(ports.https, Some("shop.example.com"), "shop.example.com", "/")
  assert status == 404
}

pub fn an_app_that_is_down_is_502_test() {
  use ports <- with_edge()
  let #(chain, key, _) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", chain, key)
  // Nothing listens there.
  fake_gateway([#("shop.example.com", #("127.0.0.1", 1))], [])

  let assert Ok(#(status, _, _, _)) =
    https_get(ports.https, Some("shop.example.com"), "shop.example.com", "/")
  assert status == 502
}

pub fn only_tls_1_2_and_1_3_are_offered_test() {
  use ports <- with_edge()
  assert tls12_only_handshake(ports.https) == Ok("tlsv1.2")
  let assert Error(reason) = tls11_handshake(ports.https)
  assert string.contains(reason, "protocol_version")
}

pub fn a_wildcard_serves_names_under_it_test() {
  use ports <- with_edge()
  let #(chain, key, leaf) = certificate("*.gooey.app")
  let assert Ok(Nil) = put_cert("*.gooey.app", chain, key)
  fake_gateway([#("shop.gooey.app", start_upstream())], [])

  let assert Ok(#(status, _, served, _)) =
    https_get(ports.https, Some("shop.gooey.app"), "shop.gooey.app", "/")
  assert status == 200
  assert served == leaf
}

/// A renewal while connections are open: the ones already through the
/// handshake finish on the old certificate, new ones get the new one,
/// nothing fails.
pub fn a_certificate_swap_does_not_disturb_open_connections_test() {
  use ports <- with_edge()
  let #(old_chain, old_key, old_leaf) = certificate("shop.example.com")
  let #(new_chain, new_key, new_leaf) = certificate("shop.example.com")
  let assert Ok(Nil) = put_cert("shop.example.com", old_chain, old_key)
  fake_gateway([#("shop.example.com", start_upstream())], [])

  let assert Ok(open) = https_open(ports.https, Some("shop.example.com"))
  let assert Ok(Nil) = put_cert("shop.example.com", new_chain, new_key)

  let assert Ok(#(status, _, served, _)) =
    https_send_get(open, "shop.example.com", "/")
  https_close(open)
  assert status == 200
  assert served == old_leaf

  let assert Ok(#(status, _, served, _)) =
    https_get(ports.https, Some("shop.example.com"), "shop.example.com", "/")
  assert status == 200
  assert served == new_leaf
}

pub fn plain_http_redirects_to_https_test() {
  use ports <- with_edge()
  let #(status, location, _) =
    http_get(ports.http, "shop.example.com:80", "/cart?id=7")
  assert status == 301
  assert location == "https://shop.example.com/cart?id=7"
}

pub fn the_acme_challenge_is_answered_not_redirected_test() {
  use ports <- with_edge()
  put_challenge("tok-cached", "tok-cached.thumbprint")
  // Not pushed yet: answered through the gateway's lookup instead.
  fake_gateway([], [#("tok-late", "tok-late.thumbprint")])

  let #(status, location, body) =
    http_get(
      ports.http,
      "shop.example.com",
      "/.well-known/acme-challenge/tok-cached",
    )
  assert #(status, location, body) == #(200, "", "tok-cached.thumbprint")

  let #(status, _, body) =
    http_get(
      ports.http,
      "anything.example",
      "/.well-known/acme-challenge/tok-late",
    )
  assert #(status, body) == #(200, "tok-late.thumbprint")

  let #(status, location, _) =
    http_get(ports.http, "shop.example.com", "/.well-known/acme-challenge/nope")
  assert #(status, location) == #(404, "")
}

// ------------------------------------------------------------------ setup

type Ports {
  Ports(https: Int, http: Int)
}

fn with_edge(run: fn(Ports) -> Nil) -> Nil {
  let #(sup, https, http) = start_edge()
  run(Ports(https:, http:))
  stop_edge(sup)
}

fn https_get(
  port: Int,
  sni: Option(String),
  host: String,
  path: String,
) -> Result(#(Int, String, BitArray, String), String) {
  case ffi_https_get(port, sni, host, path) {
    Ok(#(status, body, leaf, alpn)) ->
      Ok(#(status, text(body), leaf, text(alpn)))
    Error(e) -> Error(e)
  }
}

fn https_send_get(
  socket: TlsSocket,
  host: String,
  path: String,
) -> Result(#(Int, String, BitArray, String), String) {
  case ffi_https_send_get(socket, host, path) {
    Ok(#(status, body, leaf, alpn)) ->
      Ok(#(status, text(body), leaf, text(alpn)))
    Error(e) -> Error(e)
  }
}

fn http_get(port: Int, host: String, path: String) -> #(Int, String, String) {
  let #(status, location, body) = ffi_http_get(port, host, path)
  #(status, text(location), text(body))
}

fn upstream_request() -> Result(String, Nil) {
  case ffi_upstream_request() {
    Ok(head) -> Ok(text(head))
    Error(Nil) -> Error(Nil)
  }
}

fn text(bits: BitArray) -> String {
  let assert Ok(s) = bit_array.to_string(bits)
  s
}

type TlsSocket

@external(erlang, "edge_proxy_test_ffi", "start_edge")
fn start_edge() -> #(Pid, Int, Int)

@external(erlang, "edge_proxy_test_ffi", "stop_edge")
fn stop_edge(sup: Pid) -> Nil

@external(erlang, "edge_proxy_test_ffi", "certificate")
fn certificate(name: String) -> #(String, BitArray, BitArray)

@external(erlang, "edge_proxy_test_ffi", "put_cert")
fn put_cert(domain: String, chain: String, key: BitArray) -> Result(Nil, a)

@external(erlang, "edge_proxy_store", "put_challenge")
fn put_challenge(token: String, key_authorization: String) -> a

@external(erlang, "edge_proxy_test_ffi", "fake_gateway")
fn fake_gateway(
  routes: List(#(String, #(String, Int))),
  challenges: List(#(String, String)),
) -> Nil

@external(erlang, "edge_proxy_test_ffi", "start_upstream")
fn start_upstream() -> #(String, Int)

@external(erlang, "edge_proxy_test_ffi", "upstream_request")
fn ffi_upstream_request() -> Result(BitArray, Nil)

@external(erlang, "edge_proxy_test_ffi", "https_get")
fn ffi_https_get(
  port: Int,
  sni: Option(String),
  host: String,
  path: String,
) -> Result(#(Int, BitArray, BitArray, BitArray), String)

@external(erlang, "edge_proxy_test_ffi", "https_open")
fn https_open(port: Int, sni: Option(String)) -> Result(TlsSocket, String)

@external(erlang, "edge_proxy_test_ffi", "https_send_get")
fn ffi_https_send_get(
  socket: TlsSocket,
  host: String,
  path: String,
) -> Result(#(Int, BitArray, BitArray, BitArray), String)

@external(erlang, "edge_proxy_test_ffi", "https_close")
fn https_close(socket: TlsSocket) -> Nil

@external(erlang, "edge_proxy_test_ffi", "http_get")
fn ffi_http_get(
  port: Int,
  host: String,
  path: String,
) -> #(Int, BitArray, BitArray)

@external(erlang, "edge_proxy_test_ffi", "tls12_only_handshake")
fn tls12_only_handshake(port: Int) -> Result(String, String)

@external(erlang, "edge_proxy_test_ffi", "tls11_handshake")
fn tls11_handshake(port: Int) -> Result(String, String)

@external(erlang, "edge_proxy_test_ffi", "default_cn")
fn default_cn() -> String

@external(erlang, "edge_proxy_test_ffi", "leaf_cn")
fn leaf_cn(der: BitArray) -> String
