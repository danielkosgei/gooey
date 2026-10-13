//// Request routing on real sockets: host → app → a ready target, and what
//// the client sees when there isn't one. The fake apps answer with
//// `X-App-Id` / `X-Instance-Id`, so every assertion is "this response came
//// from the right app".

import edge_proxy/support.{
  Draining, Ready, Starting, app_target, cert, get, header, install, with_edge,
}
import gleam/list
import gleam/string

pub fn each_host_reaches_its_own_app_test() {
  use ports <- with_edge([])
  let #(shop1, _) = app_target("shop", "shop-1", Ready, 1)
  let #(blog1, _) = app_target("blog", "blog-1", Ready, 1)
  let #(api1, _) = app_target("api", "api-1", Ready, 1)
  let _ = cert("shop.example.com")
  let _ = cert("blog.example.com")
  let _ = cert("api.example.com")
  install(
    [
      #("shop.example.com", "shop", 8080),
      #("blog.example.com", "blog", 8080),
      #("api.example.com", "api", 8080),
    ],
    [
      #("shop", 8080, 1, [shop1]),
      #("blog", 8080, 1, [blog1]),
      #("api", 8080, 1, [api1]),
    ],
  )

  // Mixed traffic: every response is from the app its host names.
  let hosts = [
    #("shop.example.com", "shop", "shop-1"),
    #("blog.example.com", "blog", "blog-1"),
    #("api.example.com", "api", "api-1"),
  ]
  list.each(list.flatten(list.repeat(hosts, 10)), fn(h) {
    let #(host, app, instance) = h
    let assert Ok(response) = get(ports, host, "/", [])
    assert response.status == 200
    assert header(response, "x-app-id") == Ok(app)
    assert header(response, "x-instance-id") == Ok(instance)
    assert response.body == app <> "/" <> instance
  })
}

pub fn requests_rotate_over_the_ready_targets_only_test() {
  use ports <- with_edge([])
  let #(a, _) = app_target("shop", "shop-a", Ready, 1)
  let #(b, _) = app_target("shop", "shop-b", Ready, 1)
  let #(c, _) = app_target("shop", "shop-c", Starting, 1)
  let #(d, _) = app_target("shop", "shop-d", Draining, 1)
  let _ = cert("shop.example.com")
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [a, b, c, d]),
  ])

  let served =
    list.map(list.repeat(Nil, 20), fn(_) {
      let assert Ok(response) = get(ports, "shop.example.com", "/", [])
      let assert Ok(instance) = header(response, "x-instance-id")
      instance
    })

  // Only the ready two ever answer - the starting one isn't up yet and
  // the draining one takes no new connections - and evenly.
  assert list.unique(served) |> list.sort(string.compare)
    == ["shop-a", "shop-b"]
  assert list.count(served, fn(i) { i == "shop-a" }) == 10
}

pub fn the_selection_policy_can_be_swapped_without_touching_the_request_path_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(a, _) = app_target("shop", "shop-a", Ready, 1)
  let #(b, _) = app_target("shop", "shop-b", Ready, 1)
  let #(c, _) = app_target("shop", "shop-c", Starting, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a, b, c])])

  // A policy that always takes the last ready target (the module is in the
  // test sources): this is the seam health-aware failover plugs into.
  set_selector("edge_proxy_test_selector")
  let served =
    list.map(list.repeat(Nil, 6), fn(_) {
      let assert Ok(response) = get(ports, "shop.example.com", "/", [])
      let assert Ok(instance) = header(response, "x-instance-id")
      instance
    })
  reset_selector()
  assert list.unique(served) == ["shop-b"]
}

/// The control plane going away (a restart, a netsplit) must not empty the
/// table: the edge keeps routing from what it last knew.
pub fn losing_the_control_plane_keeps_the_routing_table_test() {
  use ports <- with_edge([])
  // Subscribed first: a snapshot is exactly what the control plane has.
  let gateway = gateway_up()
  let _ = cert("shop.example.com")
  let #(a, _) = app_target("shop", "shop-a", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a])])

  gateway_down(gateway)

  let assert Ok(response) = get(ports, "shop.example.com", "/", [])
  assert response.status == 200
  assert header(response, "x-instance-id") == Ok("shop-a")
}

@external(erlang, "edge_proxy_test_ffi", "set_selector")
fn set_selector(module: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "reset_selector")
fn reset_selector() -> Nil

@external(erlang, "edge_proxy_test_ffi", "gateway_up")
fn gateway_up() -> Gateway

@external(erlang, "edge_proxy_test_ffi", "gateway_down")
fn gateway_down(gateway: Gateway) -> Nil

type Gateway
