//// TLS termination and the plain-HTTP listener: which certificate a client
//// gets, what happens when none fits, protocol versions and ALPN, and the
//// redirect that must not touch ACME challenges.

import edge_proxy/support.{
  Draining, Ready, app_target, cert, get, get_as, install, with_edge,
}
import gleam/option.{None, Some}
import gleam/string

pub fn an_unknown_name_gets_the_default_certificate_and_421_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let conn = open_conn(ports.https, "other.example.com", "http")
  let assert Ok(#(status, _, body)) = conn_get(conn, "other.example.com", "/")
  assert status == 421
  // Nothing about the response names a customer, an app or an address.
  assert !string.contains(body, "shop")
  // The certificate presented belongs to no customer.
  assert leaf_cn(conn_cert(conn)) == "gooey edge default"
  conn_close(conn)
}

pub fn no_server_name_gets_the_default_certificate_and_421_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let assert Ok(response) = get_as(ports, None, "shop.example.com", "/", [])
  assert response.status == 421
}

pub fn a_host_that_needs_another_certificate_is_misdirected_test() {
  use ports <- with_edge([])
  let _ = cert("a.example.com")
  let _ = cert("b.example.com")
  let #(b1, _) = app_target("b", "b-1", Ready, 1)
  install([#("b.example.com", "b", 8080)], [#("b", 8080, 1, [b1])])

  // A's certificate, B's Host: not forwarded, however B is configured.
  let assert Ok(response) =
    get_as(ports, Some("a.example.com"), "b.example.com", "/", [])
  assert response.status == 421
}

pub fn a_wildcard_certificate_is_authoritative_for_every_name_it_covers_test() {
  use ports <- with_edge([])
  let leaf = cert("*.gooey.app")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  let #(blog, _) = app_target("blog", "blog-1", Ready, 1)
  install(
    [#("shop.gooey.app", "shop", 8080), #("blog.gooey.app", "blog", 8080)],
    [#("shop", 8080, 1, [shop]), #("blog", 8080, 1, [blog])],
  )

  // One connection, opened for one name, may carry the other (HTTP/2
  // clients coalesce them this way) - the certificate is valid for both.
  let conn = open_conn(ports.https, "shop.gooey.app", "http")
  let assert Ok(#(200, _, shop_body)) = conn_get(conn, "shop.gooey.app", "/")
  let assert Ok(#(200, _, blog_body)) = conn_get(conn, "blog.gooey.app", "/")
  assert conn_cert(conn) == leaf
  conn_close(conn)
  assert shop_body == "shop/shop-1"
  assert blog_body == "blog/blog-1"

  // But a name outside the wildcard is not covered by it.
  let assert Ok(other) =
    get_as(ports, Some("shop.gooey.app"), "shop.other.com", "/", [])
  assert other.status == 421
}

/// A renewal while connections are open: ones already through their
/// handshake finish on the old certificate, new ones get the new one, and
/// nothing fails.
pub fn a_certificate_swap_does_not_disturb_open_connections_test() {
  use ports <- with_edge([])
  let old_leaf = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let open = open_conn(ports.https, "shop.example.com", "http")
  let assert Ok(#(200, _, _)) = conn_get(open, "shop.example.com", "/")

  let new_leaf = cert("shop.example.com")
  assert new_leaf != old_leaf

  let assert Ok(#(200, _, _)) = conn_get(open, "shop.example.com", "/")
  assert conn_cert(open) == old_leaf
  conn_close(open)

  let fresh = open_conn(ports.https, "shop.example.com", "http")
  let assert Ok(#(200, _, _)) = conn_get(fresh, "shop.example.com", "/")
  assert conn_cert(fresh) == new_leaf
  conn_close(fresh)
}

pub fn only_tls_1_2_and_1_3_are_offered_test() {
  use ports <- with_edge([])
  assert tls_handshake(ports.https, "tlsv1.2") == Ok("tlsv1.2")
  assert tls_handshake(ports.https, "tlsv1.3") == Ok("tlsv1.3")
  let assert Error(reason) = tls_handshake(ports.https, "tlsv1.1")
  assert string.contains(reason, "protocol_version")
}

pub fn http2_is_negotiated_when_offered_and_works_end_to_end_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  // gun offers h2 and gets it; the app behind speaks only HTTP/1.1.
  let conn = open_conn(ports.https, "shop.example.com", "http2")
  assert conn_alpn(conn) == "h2"
  let assert Ok(#(200, headers, body)) = conn_get(conn, "shop.example.com", "/")
  assert body == "shop/shop-1"
  assert list_has(headers, "x-app-id", "shop")
  // Several requests multiplexed over the one connection.
  let assert Ok(#(200, _, _)) = conn_get(conn, "shop.example.com", "/a")
  let assert Ok(#(200, _, _)) = conn_get(conn, "shop.example.com", "/b")
  conn_close(conn)

  // A client that offers only HTTP/1.1 gets that.
  let h1 = open_conn(ports.https, "shop.example.com", "http")
  assert conn_alpn(h1) == "http/1.1"
  conn_close(h1)
}

pub fn draining_targets_are_not_a_reason_to_fail_a_request_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(old, _) = app_target("shop", "shop-old", Draining, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [old])])
  // The only target is draining: nothing to send to - and not a connection
  // error: a clean 503.
  let assert Ok(response) = get(ports, "shop.example.com", "/", [])
  assert response.status == 503
}

// ---------------------------------------------------- the HTTP listener

pub fn plain_http_redirects_to_https_test() {
  use ports <- with_edge([])
  let #(status, location, _) =
    http_get(ports.http, "shop.example.com:80", "/cart?id=7")
  assert status == 301
  assert location == "https://shop.example.com/cart?id=7"
}

pub fn the_acme_challenge_is_answered_not_redirected_test() {
  use ports <- with_edge([])
  put_challenge("tok-cached", "tok-cached.thumbprint")

  let #(status, location, body) =
    http_get(
      ports.http,
      "shop.example.com",
      "/.well-known/acme-challenge/tok-cached",
    )
  assert #(status, location, body) == #(200, "", "tok-cached.thumbprint")

  let #(status, location, _) =
    http_get(ports.http, "shop.example.com", "/.well-known/acme-challenge/nope")
  assert #(status, location) == #(404, "")
}

fn list_has(headers: List(#(String, String)), name: String, value: String) {
  case headers {
    [] -> False
    [#(n, v), ..rest] ->
      case n == name && v == value {
        True -> True
        False -> list_has(rest, name, value)
      }
  }
}

pub type Conn

@external(erlang, "edge_proxy_test_ffi", "open_conn")
fn ffi_open_conn(
  port: Int,
  sni: String,
  protocol: String,
) -> Result(Conn, String)

fn open_conn(port: Int, sni: String, protocol: String) -> Conn {
  let assert Ok(conn) = ffi_open_conn(port, sni, protocol)
  conn
}

@external(erlang, "edge_proxy_test_ffi", "conn_get")
fn conn_get(
  conn: Conn,
  host: String,
  path: String,
) -> Result(#(Int, List(#(String, String)), String), String)

@external(erlang, "edge_proxy_test_ffi", "conn_close")
fn conn_close(conn: Conn) -> Nil

@external(erlang, "edge_proxy_test_ffi", "conn_cert")
fn conn_cert(conn: Conn) -> BitArray

@external(erlang, "edge_proxy_test_ffi", "conn_alpn")
fn conn_alpn(conn: Conn) -> String

@external(erlang, "edge_proxy_test_ffi", "tls_handshake")
fn tls_handshake(port: Int, version: String) -> Result(String, String)

@external(erlang, "edge_proxy_test_ffi", "leaf_cn")
fn leaf_cn(der: BitArray) -> String

@external(erlang, "edge_proxy_test_ffi", "put_challenge")
fn put_challenge(token: String, key_authorization: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "http_get")
fn http_get(port: Int, host: String, path: String) -> #(Int, String, String)
