//// What goes to the instance and what comes back: headers, the error
//// cases, bodies of every framing, large and slow transfers, and how
//// upstream connections are reused. Real sockets; the fake apps record
//// exactly what they were sent.

import edge_proxy/support.{
  Body, Header, Method, Ready, Starting, app_connections, app_requests,
  app_target, cert, get, header, install, stop_app, with_edge,
}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string

// ------------------------------------------------------------- headers

pub fn the_instance_sees_what_the_edge_sets_not_what_the_client_claims_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(response) =
    get(ports, "shop.example.com", "/cart?id=7&x=%20y", [
      Header("x-forwarded-for", "6.6.6.6"),
      Header("x-forwarded-host", "evil.example"),
      Header("x-forwarded-proto", "http"),
      Header("forwarded", "for=6.6.6.6"),
      Header("x-real-ip", "6.6.6.6"),
      Header("x-request-id", "client-chosen"),
      Header("connection", "x-secret"),
      Header("x-secret", "hop"),
      Header("keep-alive", "timeout=5"),
      Header("x-custom", "kept"),
    ])
  assert response.status == 200

  let assert Ok(head) = upstream_request("shop-1")
  let head = string.lowercase(head)
  // The path and query arrive as sent.
  assert string.starts_with(head, "get /cart?id=7&x=%20y http/1.1\r\n")
  // Set by the edge - once each, overwriting whatever the client said.
  assert count(head, "x-forwarded-for: ") == 1
  assert string.contains(head, "x-forwarded-for: 127.0.0.1\r\n")
  assert string.contains(head, "x-forwarded-proto: https\r\n")
  assert string.contains(head, "x-forwarded-host: shop.example.com\r\n")
  assert string.contains(head, "host: shop.example.com\r\n")
  assert !string.contains(head, "6.6.6.6")
  assert !string.contains(head, "evil.example")
  assert !string.contains(head, "client-chosen")
  assert !string.contains(head, "forwarded: for")
  // Connection-specific headers, and what `Connection` names, stop here.
  assert !string.contains(head, "x-secret")
  assert !string.contains(head, "keep-alive")
  // Everything else passes.
  assert string.contains(head, "x-custom: kept\r\n")
  // The request id: one, made by the edge, also given back to the client.
  assert count(head, "x-request-id: ") == 1
  let assert Ok(id) = header(response, "x-request-id")
  assert string.length(id) == 16
  assert string.contains(head, "x-request-id: " <> id <> "\r\n")
}

pub fn the_response_comes_back_without_connection_headers_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  // The app answers `Connection: close`; that is between the edge and the
  // app, not a message for the client.
  let assert Ok(response) = get(ports, "shop.example.com", "/close", [])
  assert response.status == 200
  assert response.body == "ok"
  assert header(response, "connection") == Error(Nil)
  assert header(response, "x-app-id") == Ok("shop")
}

pub fn repeated_set_cookie_headers_arrive_intact_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(response) = get(ports, "shop.example.com", "/cookies", [])
  let cookies =
    list.filter_map(response.headers, fn(h) {
      case h.0 == "set-cookie" {
        True -> Ok(h.1)
        False -> Error(Nil)
      }
    })
    |> list.sort(string.compare)
  assert cookies == ["a=1; Path=/", "b=2; HttpOnly"]
}

// ---------------------------------------------------------- the errors

pub fn a_host_with_no_app_is_404_and_says_nothing_about_the_platform_test() {
  use ports <- with_edge([])
  // The certificate exists (so the name is served over TLS) but no app has
  // the host.
  let _ = cert("ghost.example.com")
  let assert Ok(response) = get(ports, "ghost.example.com", "/", [])
  assert response.status == 404
  assert !string.contains(response.body, "ghost")
}

pub fn an_app_with_no_ready_target_is_503_with_retry_after_test() {
  use ports <- with_edge([#("retry_after_seconds", 7)])
  let _ = cert("shop.example.com")
  let #(booting, _) = app_target("shop", "shop-1", Starting, 1)
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [booting]),
  ])

  let assert Ok(response) = get(ports, "shop.example.com", "/", [])
  assert response.status == 503
  assert header(response, "retry-after") == Ok("7")
}

pub fn an_instance_that_refuses_connections_is_502_without_its_address_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, handle) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])
  stop_app(handle)

  let assert Ok(response) = get(ports, "shop.example.com", "/", [])
  assert response.status == 502
  // Nothing about where the instance is: no mesh address, port or id.
  assert !string.contains(response.body, "127.0.0.1")
  assert !string.contains(response.body, int.to_string(shop.port))
  assert !string.contains(response.body, "shop-1")
}

pub fn an_instance_that_never_answers_is_504_test() {
  use ports <- with_edge([#("upstream_timeout_ms", 300)])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(response) = get(ports, "shop.example.com", "/hold", [])
  assert response.status == 504
}

pub fn a_host_that_cannot_be_a_name_is_a_bad_request_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])
  // An IP literal is never an app's name.
  let assert Ok(response) = get(ports, "127.0.0.1", "/", [])
  assert response.status == 400
}

// -------------------------------------------------------------- bodies

pub fn a_request_body_with_a_length_reaches_the_instance_whole_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let payload = string.repeat("0123456789", 20_000)
  let assert Ok(response) =
    get(ports, "shop.example.com", "/echo", [
      Method("POST"),
      Body(payload),
    ])
  assert response.status == 200
  assert response.body == payload
  let assert Ok(head) = upstream_request("shop-1")
  assert string.contains(
    string.lowercase(head),
    "content-length: " <> int.to_string(string.length(payload)) <> "\r\n",
  )
}

pub fn a_body_of_unknown_length_is_streamed_on_over_either_protocol_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let pieces = ["alpha-", "beta-", string.repeat("g", 70_000), "-delta"]
  // HTTP/1.1 chunked, and HTTP/2 DATA frames: both reach the HTTP/1.1
  // instance as a chunked request.
  list.each(["http", "http2"], fn(protocol) {
    let assert Ok(#(200, _, body)) =
      post_streamed(ports.https, "shop.example.com", "/echo", protocol, pieces)
    assert body == string.concat(pieces)
    let assert Ok(head) = upstream_request("shop-1")
    assert string.contains(
      string.lowercase(head),
      "transfer-encoding: chunked\r\n",
    )
  })
}

pub fn a_chunked_response_with_trailers_is_relayed_whole_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(response) = get(ports, "shop.example.com", "/chunked", [])
  assert response.status == 200
  assert response.body == "abbccc"
}

pub fn a_head_response_keeps_its_length_and_has_no_body_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(response) =
    get(ports, "shop.example.com", "/head", [Method("HEAD")])
  assert response.status == 200
  assert header(response, "content-length") == Ok("1234")
  assert response.body == ""
}

pub fn large_bodies_cross_the_edge_intact_in_both_directions_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  // 20 MB down...
  let assert Ok(down) = get(ports, "shop.example.com", "/big/20000000", [])
  assert down.status == 200
  assert string.length(down.body) == 20_000_000
  // ...and 8 MB up and back.
  let payload = string.repeat("abcdefgh", 1_000_000)
  let assert Ok(up) =
    get(ports, "shop.example.com", "/echo", [Method("POST"), Body(payload)])
  assert up.body == payload
}

/// The edge must not read a fast instance's whole response into memory for
/// a client that isn't reading: here a 60 MB download to a client that
/// stalls for a second right after the response starts.
pub fn a_slow_client_does_not_make_the_edge_buffer_the_download_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let #(received, baseline, peak) =
    slow_download(ports.https, "shop.example.com", "/big/60000000", 1000)
  // The head and all 60 MB arrive...
  assert received > 60_000_000
  // ...and while the client stalled the VM grew by a small fraction of it.
  assert peak - baseline < 25_000_000
}

// ---------------------------------------------------------- the pool

pub fn sequential_requests_share_one_upstream_connection_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, handle) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  list.each(list.repeat(Nil, 30), fn(_) {
    let assert Ok(response) = get(ports, "shop.example.com", "/", [])
    assert response.status == 200
  })

  // 30 requests, each on a client connection of its own, one connection to
  // the instance.
  assert app_requests(handle) == 30
  assert app_connections(handle) == 1
  assert pool_idle(shop.host, shop.port) == 1
}

pub fn concurrent_requests_use_as_many_connections_as_they_need_then_reuse_them_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, handle) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let statuses = parallel_get(ports.https, "shop.example.com", "/slow/300", 10)
  assert list.all(statuses, fn(s) { s == 200 })
  let opened = app_connections(handle)
  assert opened >= 2 && opened <= 10

  // Sequential traffic now needs none of its own.
  list.each(list.repeat(Nil, 10), fn(_) {
    let assert Ok(_) = get(ports, "shop.example.com", "/", [])
  })
  assert app_connections(handle) == opened
}

pub fn a_response_that_says_close_is_not_reused_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, handle) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(_) = get(ports, "shop.example.com", "/close", [])
  let assert Ok(response) = get(ports, "shop.example.com", "/", [])
  assert response.status == 200
  assert app_connections(handle) == 2
}

/// An instance can hang up on an idle connection without a word. The
/// edge finds out before using it, not by failing a request.
pub fn a_connection_the_instance_closed_while_idle_is_not_used_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(shop, handle) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(first) = get(ports, "shop.example.com", "/drop", [])
  assert first.status == 200
  // The app hangs up on the (pooled) connection.
  process.sleep(300)

  list.each(list.repeat(Nil, 5), fn(_) {
    let assert Ok(response) = get(ports, "shop.example.com", "/", [])
    assert response.status == 200
  })
  assert app_connections(handle) == 2
}

// ----------------------------------------------------------- metrics

pub fn metrics_count_requests_per_app_and_target_and_the_errors_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let _ = cert("ghost.example.com")
  let #(shop, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [shop])])

  let assert Ok(_) = get(ports, "shop.example.com", "/", [])
  let assert Ok(_) = get(ports, "shop.example.com", "/", [])
  let assert Ok(_) = get(ports, "shop.example.com", "/status/500", [])
  let assert Ok(_) = get(ports, "ghost.example.com", "/", [])

  let text = metrics()
  assert string.contains(
    text,
    "gooey_edge_requests_total{app=\"shop\",target=\"shop-1\",class=\"2xx\"} 2",
  )
  assert string.contains(
    text,
    "gooey_edge_requests_total{app=\"shop\",target=\"shop-1\",class=\"5xx\"} 1",
  )
  assert string.contains(text, "gooey_edge_errors_total{code=\"404\"} 1")
  assert string.contains(text, "gooey_edge_routing_hosts 1")
  assert string.contains(
    text,
    "gooey_edge_routing_targets{app=\"shop\",state=\"ready\"} 1",
  )
  assert string.contains(text, "gooey_edge_routing_sync_age_seconds")
}

// ------------------------------------------------------------ helpers

fn count(haystack: String, needle: String) -> Int {
  list.length(string.split(haystack, needle)) - 1
}

fn upstream_request(instance: String) -> Result(String, Nil) {
  case ffi_upstream_request(instance) {
    Ok(head) -> Ok(support.text(head))
    Error(Nil) -> Error(Nil)
  }
}

fn post_streamed(
  port: Int,
  host: String,
  path: String,
  protocol: String,
  pieces: List(String),
) -> Result(#(Int, List(#(String, String)), String), String) {
  case ffi_post_streamed(port, host, host, path, #(protocol, pieces)) {
    Ok(#(status, headers, body)) -> Ok(#(status, headers, support.text(body)))
    Error(e) -> Error(e)
  }
}

@external(erlang, "edge_proxy_test_ffi", "upstream_request")
fn ffi_upstream_request(instance: String) -> Result(BitArray, Nil)

@external(erlang, "edge_proxy_test_ffi", "post_streamed")
fn ffi_post_streamed(
  port: Int,
  sni: String,
  host: String,
  path: String,
  body: #(String, List(String)),
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "edge_proxy_test_ffi", "slow_download")
fn slow_download(
  port: Int,
  host: String,
  path: String,
  pause_ms: Int,
) -> #(Int, Int, Int)

@external(erlang, "edge_proxy_test_ffi", "pool_idle")
fn pool_idle(host: String, port: Int) -> Int

@external(erlang, "edge_proxy_test_ffi", "parallel_get")
fn parallel_get(port: Int, host: String, path: String, n: Int) -> List(Int)

@external(erlang, "edge_proxy_test_ffi", "metrics")
fn metrics_bits() -> BitArray

fn metrics() -> String {
  support.text(metrics_bits())
}
