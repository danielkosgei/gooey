//// Routing while apps are deployed: several apps under continuous mixed
//// load through a cold rolling deploy of one of them, then a hot upgrade
//// and its rollback. What is asserted is what users would notice - every
//// request answered, by the right app, never by an instance that was not
//// ready yet or had started draining.
////
//// The instances that "are not ready" here actively hang up on whoever
//// connects (a VM that is up but whose app isn't listening), so a request
//// that wrongly reached one would be an error, not a lucky success.

import edge_proxy/support.{
  type App, Draining, Ready, Starting, Target, app_target, cert, install,
  push_group, stop_app, with_edge,
}
import gleam/list
import gleam/string

type Sample =
  #(Int, Int, String, String)

pub fn a_rolling_cold_deploy_under_load_drops_nothing_test() {
  list.each(["http", "http2"], fn(protocol) {
    use ports <- with_edge([])
    let hosts = ["shop.example.com", "blog.example.com", "api.example.com"]
    list.each(hosts, cert)

    let #(shop_old1, app_old1) = app_target("shop", "shop-old-1", Ready, 1)
    let #(shop_old2, app_old2) = app_target("shop", "shop-old-2", Ready, 1)
    let #(blog1, _) = app_target("blog", "blog-1", Ready, 1)
    let #(api1, _) = app_target("api", "api-1", Ready, 1)
    let #(api2, _) = app_target("api", "api-2", Ready, 1)
    install(
      [
        #("shop.example.com", "shop", 8080),
        #("blog.example.com", "blog", 8080),
        #("api.example.com", "api", 8080),
      ],
      [
        #("shop", 8080, 1, [shop_old1, shop_old2]),
        #("blog", 8080, 1, [blog1]),
        #("api", 8080, 1, [api1, api2]),
      ],
    )

    let load = hammer(ports.https, hosts, 12, protocol)
    sleep(400)

    // The new release's instances boot. The scheduler has them `starting`
    // - and they aren't listening yet.
    let #(new1, app_new1) = app_target("shop", "shop-new-1", Starting, 2)
    let #(new2, app_new2) = app_target("shop", "shop-new-2", Starting, 2)
    set_down(app_new1)
    set_down(app_new2)
    push_group(support.epoch, "shop", 8080, 2, [
      shop_old1,
      shop_old2,
      new1,
      new2,
    ])
    sleep(400)

    // They become healthy: the scheduler marks them running.
    set_normal(app_new1)
    set_normal(app_new2)
    // Read before the push: a request that started before it began can't have
    // seen the new instances as ready, but one that started while it was
    // being applied might have (and rightly so).
    let ready_at = now_ms()
    push_group(support.epoch, "shop", 8080, 3, [
      shop_old1,
      shop_old2,
      Target(..new1, state: Ready),
      Target(..new2, state: Ready),
    ])
    sleep(400)

    // Cutover: the old instances are told to drain...
    push_group(support.epoch, "shop", 8080, 4, [
      Target(..shop_old1, state: Draining),
      Target(..shop_old2, state: Draining),
      Target(..new1, state: Ready),
      Target(..new2, state: Ready),
    ])
    let drain_at = now_ms()
    sleep(400)

    // ...and later their VMs are stopped, and they leave the list.
    stop_app(app_old1)
    stop_app(app_old2)
    push_group(support.epoch, "shop", 8080, 5, [
      Target(..new1, state: Ready),
      Target(..new2, state: Ready),
    ])
    sleep(400)

    let samples = hammer_stop(load)
    check(samples, ready_at, drain_at)
  })
}

fn check(samples: List(Sample), ready_at: Int, drain_at: Int) -> Nil {
  // A real amount of traffic.
  assert list.length(samples) > 200

  // Every request was answered...
  let failed = list.filter(samples, fn(s) { s.1 != 200 })
  assert failed == []

  // ...by the app its host names.
  list.each(samples, fn(s) {
    let #(_, _, host, instance) = s
    assert string.starts_with(instance, app_of(host) <> "-")
  })

  // Nothing reached the new instances before they were ready - they would
  // have hung up on it.
  let early_new =
    list.filter(samples, fn(s) {
      s.0 < ready_at - 5 && string.contains(s.3, "shop-new")
    })
  assert early_new == []

  // Once the old instances were told to drain, no request that started
  // after that went to them. (Timestamps are milliseconds: one taken in the
  // very millisecond of the drain may have been taken just before it landed,
  // so the margin.)
  let late_old =
    list.filter(samples, fn(s) {
      s.0 > drain_at + 5 && string.contains(s.3, "shop-old")
    })
  assert late_old == []

  // And the new instances really did take over.
  assert list.any(samples, fn(s) { s.0 >= drain_at && s.3 == "shop-new-1" })
  assert list.any(samples, fn(s) { s.0 >= drain_at && s.3 == "shop-new-2" })
}

fn app_of(host: String) -> String {
  case host {
    "shop.example.com" -> "shop"
    "blog.example.com" -> "blog"
    _ -> "api"
  }
}

pub fn a_hot_upgrade_and_its_rollback_under_load_change_nothing_for_clients_test() {
  use ports <- with_edge([])
  let hosts = ["shop.example.com", "api.example.com"]
  list.each(hosts, cert)
  let #(shop1, _) = app_target("shop", "shop-1", Ready, 1)
  let #(shop2, _) = app_target("shop", "shop-2", Ready, 1)
  let #(api1, _) = app_target("api", "api-1", Ready, 1)
  install(
    [#("shop.example.com", "shop", 8080), #("api.example.com", "api", 8080)],
    [#("shop", 8080, 1, [shop1, shop2]), #("api", 8080, 1, [api1])],
  )

  let load = hammer(ports.https, hosts, 10, "http")
  sleep(300)

  // The release 1 -> 2 upgrade of each instance in turn, then both rolled
  // back: the instances stay, their release changes.
  let steps = [
    [Target(..shop1, release: 2), shop2],
    [Target(..shop1, release: 2), Target(..shop2, release: 2)],
    [Target(..shop1, release: 1), Target(..shop2, release: 2)],
    [shop1, shop2],
  ]
  list.index_fold(steps, Nil, fn(_, targets, i) {
    push_group(support.epoch, "shop", 8080, i + 2, targets)
    sleep(250)
    Nil
  })

  let samples = hammer_stop(load)
  assert list.length(samples) > 100
  assert list.filter(samples, fn(s) { s.1 != 200 }) == []
  // Both shop instances kept serving throughout - none was taken out.
  assert list.any(samples, fn(s) { s.3 == "shop-1" })
  assert list.any(samples, fn(s) { s.3 == "shop-2" })
}

pub fn an_app_scaled_up_while_serving_gets_traffic_as_soon_as_it_is_ready_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(first, _) = app_target("shop", "shop-1", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [first])])

  let load = hammer(ports.https, ["shop.example.com"], 6, "http")
  sleep(300)
  let #(second, _) = app_target("shop", "shop-2", Ready, 1)
  push_group(support.epoch, "shop", 8080, 2, [first, second])
  let scaled_at = now_ms()
  sleep(400)

  let samples = hammer_stop(load)
  assert list.filter(samples, fn(s) { s.1 != 200 }) == []
  assert list.any(samples, fn(s) { s.0 >= scaled_at && s.3 == "shop-2" })
  assert !list.any(samples, fn(s) { s.0 < scaled_at - 5 && s.3 == "shop-2" })
}

// ------------------------------------------------------------ helpers

fn set_down(app: App) -> Nil {
  set_app_mode(app, "down")
}

fn set_normal(app: App) -> Nil {
  set_app_mode(app, "normal")
}

fn hammer(
  port: Int,
  hosts: List(String),
  workers: Int,
  protocol: String,
) -> Load {
  ffi_hammer(port, hosts, workers, protocol)
}

fn hammer_stop(load: Load) -> List(Sample) {
  ffi_hammer_stop(load)
}

pub type Load

@external(erlang, "edge_proxy_test_ffi", "hammer")
fn ffi_hammer(
  port: Int,
  hosts: List(String),
  workers: Int,
  protocol: String,
) -> Load

@external(erlang, "edge_proxy_test_ffi", "hammer_stop")
fn ffi_hammer_stop(load: Load) -> List(Sample)

@external(erlang, "edge_proxy_test_ffi", "set_app_mode")
fn set_app_mode(app: App, mode: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "timer", "sleep")
fn sleep(ms: Int) -> a
