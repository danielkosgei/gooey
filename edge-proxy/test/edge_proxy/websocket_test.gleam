//// Upgraded connections (WebSockets): chosen once and pinned for life,
//// reconnect affinity, and what drain, a hot upgrade, a rollback and an
//// instance going away each do to the connections open on a target. The
//// fake app's WebSocket answers every text frame with `<instance>:<text>`
//// and puts its instance in the handshake response's `X-Instance-Id`.

import edge_proxy/support.{
  Draining, Ready, Target, app_target, cert, install, push_group, wait_until,
  with_edge,
}
import gleam/int
import gleam/list
import gleam/string

pub type Ws

pub type Event {
  Text(String)
  Close(Int)
  Closed
  Timeout
}

fn two_instance_shop(
  ports: support.Ports,
) -> #(support.Target, support.Target, support.App, support.App) {
  let _ = cert("shop.example.com")
  let #(a, app_a) = app_target("shop", "inst-a", Ready, 1)
  let #(b, app_b) = app_target("shop", "inst-b", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a, b])])
  let _ = ports
  #(a, b, app_a, app_b)
}

// ------------------------------------------------------------ sticky

pub fn a_websocket_stays_on_the_instance_it_landed_on_for_its_whole_life_test() {
  use ports <- with_edge([])
  let #(_, _, _, _) = two_instance_shop(ports)

  let sockets =
    list.map(list.repeat(Nil, 12), fn(_) {
      let #(conn, headers) = open(ports, [])
      let assert Ok(instance) = list.key_find(headers, "x-instance-id")
      #(conn, instance)
    })

  // Round-robin put them on both instances...
  let on_a = list.count(sockets, fn(s) { s.1 == "inst-a" })
  assert on_a == 6

  // ...and interleaved traffic on all of them only ever meets the one
  // instance each landed on.
  list.each([1, 2, 3, 4, 5, 6, 7, 8], fn(round) {
    list.each(sockets, fn(s) {
      send(s.0, "ping " <> int.to_string(round))
      assert recv(s.0, 3000) == Text(s.1 <> ":ping " <> int.to_string(round))
    })
  })
  list.each(sockets, fn(s) { close(s.0) })
}

pub fn many_sockets_ping_continuously_and_none_ever_changes_instance_test() {
  use ports <- with_edge([])
  let #(_, _, _, _) = two_instance_shop(ports)

  let sockets =
    list.map(list.repeat(Nil, 30), fn(_) {
      let #(conn, headers) = open(ports, [])
      let assert Ok(instance) = list.key_find(headers, "x-instance-id")
      #(conn, instance)
    })

  // 30 sockets, a message each every 25ms for ~3s (set GOOEY_EDGE_SOAK_SECONDS
  // in the control plane's integration test for the minutes-long version).
  let deadline = now_ms() + 3000
  soak(sockets, deadline, 0)
  list.each(sockets, fn(s) { close(s.0) })
}

fn soak(sockets: List(#(Ws, String)), deadline: Int, n: Int) -> Nil {
  case now_ms() >= deadline {
    True -> Nil
    False -> {
      list.each(sockets, fn(s) {
        send(s.0, int.to_string(n))
        assert recv(s.0, 3000) == Text(s.1 <> ":" <> int.to_string(n))
      })
      sleep(25)
      soak(sockets, deadline, n + 1)
    }
  }
}

// ---------------------------------------------------------- affinity

pub fn reconnects_with_the_affinity_cookie_return_to_the_same_instance_test() {
  use ports <- with_edge([])
  let #(_, _, _, _) = two_instance_shop(ports)

  let #(first, headers) = open(ports, [])
  let assert Ok(instance) = list.key_find(headers, "x-instance-id")
  close(first)

  // The handshake set the instance's own cookie and ours; ours is signed
  // and says nothing about where it points.
  let cookies = set_cookies(headers)
  assert list.any(cookies, fn(c) { c == "app=1" })
  let assert Ok(affinity) =
    list.find(cookies, fn(c) { string.starts_with(c, "gooey_affinity=") })
  assert string.contains(affinity, "Secure")
  assert string.contains(affinity, "HttpOnly")
  assert !string.contains(affinity, "inst-")
  let value = cookie_value(affinity)

  // Eight reconnects with it: always the same instance (round-robin alone
  // would alternate).
  list.each(list.repeat(Nil, 8), fn(_) {
    let #(conn, h) = open(ports, [#("cookie", "gooey_affinity=" <> value)])
    assert list.key_find(h, "x-instance-id") == Ok(instance)
    close(conn)
  })

  // A forged cookie is ignored - the connection is made, and routed like
  // any other.
  let seen =
    list.map(list.repeat(Nil, 8), fn(_) {
      let #(conn, h) =
        open(ports, [#("cookie", "gooey_affinity=" <> flip(value))])
      let assert Ok(i) = list.key_find(h, "x-instance-id")
      close(conn)
      i
    })
  assert list.unique(seen) |> list.length == 2
}

pub fn a_pin_to_an_instance_that_is_no_longer_ready_is_ignored_test() {
  use ports <- with_edge([])
  let #(a, b, _, _) = two_instance_shop(ports)

  // Pin to inst-a, whichever the first connect gave.
  let #(conn, headers) = open(ports, [])
  let assert Ok(pinned) = list.key_find(headers, "x-instance-id")
  let value = cookie_value(affinity_cookie(headers))
  close(conn)

  // That instance starts draining.
  let #(drained, other) = case pinned == "inst-a" {
    True -> #(a, b)
    False -> #(b, a)
  }
  push_group(support.epoch, "shop", 8080, 2, [
    Target(..drained, state: Draining),
    other,
  ])

  list.each(list.repeat(Nil, 4), fn(_) {
    let #(c, h) = open(ports, [#("cookie", "gooey_affinity=" <> value)])
    assert list.key_find(h, "x-instance-id") == Ok(other.id)
    close(c)
  })
}

// ----------------------------------------------------------- draining

pub fn drain_closes_remaining_sockets_with_going_away_after_the_timeout_test() {
  use ports <- with_edge([#("drain_timeout_ms", 500)])
  let #(a, b, _, _) = two_instance_shop(ports)

  let #(conn, headers) = open(ports, [])
  let assert Ok(inst) = list.key_find(headers, "x-instance-id")
  let #(draining, staying) = case inst == "inst-a" {
    True -> #(a, b)
    False -> #(b, a)
  }
  assert ws_count(draining.id) == 1

  push_group(support.epoch, "shop", 8080, 2, [
    Target(..draining, state: Draining),
    staying,
  ])

  // Open connections carry on while it drains...
  send(conn, "still here")
  assert recv(conn, 2000) == Text(inst <> ":still here")
  // ...but nothing new lands on it.
  list.each(list.repeat(Nil, 6), fn(_) {
    let #(c, h) = open(ports, [])
    assert list.key_find(h, "x-instance-id") == Ok(staying.id)
    close(c)
  })

  // At the timeout the client is told to go away - code 1001 - so it
  // reconnects (to a ready instance).
  assert recv(conn, 4000) == Close(1001)

  // The drained instance is then forgotten by the edge.
  assert wait_until(fn() { ws_count(draining.id) == 0 }, 2000)
  assert wait_until(fn() { !has_target(draining.id) }, 2000)
  assert going_away_closes() >= 1
}

pub fn an_instance_nobody_is_connected_to_is_dropped_the_moment_it_drains_test() {
  use ports <- with_edge([#("drain_timeout_ms", 60_000)])
  let #(a, b, _, _) = two_instance_shop(ports)

  push_group(support.epoch, "shop", 8080, 2, [Target(..a, state: Draining), b])
  assert wait_until(fn() { !has_target(a.id) }, 2000)
  assert has_target(b.id)
}

pub fn a_socket_is_closed_going_away_between_frames_never_inside_one_test() {
  use ports <- with_edge([#("drain_timeout_ms", 1)])
  let _ = cert("shop.example.com")
  let #(a, _) = app_target("shop", "inst-a", Ready, 1)
  let #(b, _) = app_target("shop", "inst-b", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a])])

  let #(conn, _) = open(ports, [])
  // The instance starts a 1 MB frame it sends over a third of a second...
  send(conn, "big")
  sleep(80)
  // ...and the target drains in the middle of it. (Drain timeout 1 ms: the
  // edge wants to say goodbye at its next check.)
  push_group(support.epoch, "shop", 8080, 2, [Target(..a, state: Draining), b])

  // The frame arrives whole, and only then the close.
  assert recv(conn, 5000) == Text(string.repeat("B", 1_048_576))
  assert recv(conn, 5000) == Close(1001)
}

pub fn a_target_the_control_plane_removed_closes_its_sockets_test() {
  use ports <- with_edge([])
  let #(a, b, _, _) = two_instance_shop(ports)

  let #(conn, headers) = open(ports, [])
  let assert Ok(inst) = list.key_find(headers, "x-instance-id")
  let #(gone, kept) = case inst == "inst-a" {
    True -> #(a, b)
    False -> #(b, a)
  }
  // The instance is gone (stopped, its node lost): no longer listed.
  push_group(support.epoch, "shop", 8080, 2, [kept])
  assert recv(conn, 4000) == Close(1001)
  assert !has_target(gone.id)
}

// ------------------------------------------------------- hot upgrades

/// A hot upgrade keeps the instance and swaps its code: for routing, one
/// target's release changes. Sockets on it must not notice - and a
/// rollback is the same in reverse.
pub fn sockets_survive_a_hot_upgrade_and_its_rollback_test() {
  use ports <- with_edge([#("drain_timeout_ms", 200)])
  let #(a, b, _, _) = two_instance_shop(ports)

  let sockets =
    list.map(list.repeat(Nil, 6), fn(_) {
      let #(conn, headers) = open(ports, [])
      let assert Ok(inst) = list.key_find(headers, "x-instance-id")
      #(conn, inst)
    })

  // Upgrade a, then b (release 1 -> 2), as the rollout does one instance
  // at a time; then roll both back. After each step every socket still
  // talks to its instance.
  let steps = [
    [Target(..a, release: 2), b],
    [Target(..a, release: 2), Target(..b, release: 2)],
    [Target(..a, release: 1), Target(..b, release: 2)],
    [Target(..a, release: 1), Target(..b, release: 1)],
  ]
  list.index_fold(steps, Nil, fn(_, targets, i) {
    push_group(support.epoch, "shop", 8080, i + 2, targets)
    sleep(300)
    list.each(sockets, fn(s) {
      send(s.0, "after step " <> int.to_string(i))
      assert recv(s.0, 3000) == Text(s.1 <> ":after step " <> int.to_string(i))
    })
    // The targets were updated in place, never removed.
    assert has_target(a.id) && has_target(b.id)
    assert ws_count(a.id) + ws_count(b.id) == 6
    Nil
  })
  assert going_away_closes() == 0
  list.each(sockets, fn(s) { close(s.0) })
}

// ------------------------------------------------------- the edges

pub fn a_refused_upgrade_is_an_ordinary_response_test() {
  use ports <- with_edge([])
  let #(_, _, _, _) = two_instance_shop(ports)
  // The app answers /status/400 with 400, not 101: the client gets that.
  let assert Error(reason) =
    ws_open(ports.https, "shop.example.com", "/status/400", [])
  assert reason == "refused:400"
}

pub fn an_upgraded_connection_with_no_traffic_is_closed_after_the_idle_limit_test() {
  use ports <- with_edge([#("upgrade_idle_ms", 300)])
  let #(_, _, _, _) = two_instance_shop(ports)

  let #(conn, _) = open(ports, [])
  send(conn, "hello")
  let assert Text(_) = recv(conn, 2000)
  // Silence for longer than the limit.
  assert wait_until(fn() { ws_down(conn, 100) }, 3000)
}

pub fn websocket_metrics_follow_the_open_connections_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(a, _) = app_target("shop", "inst-a", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a])])

  let #(c1, _) = open(ports, [])
  let #(c2, _) = open(ports, [])
  assert wait_until(fn() { ws_count("inst-a") == 2 }, 2000)
  assert string.contains(
    metrics(),
    "gooey_edge_websockets_active{app=\"shop\",target=\"inst-a\"} 2",
  )
  close(c1)
  close(c2)
  assert wait_until(fn() { ws_count("inst-a") == 0 }, 2000)
  assert string.contains(
    metrics(),
    "gooey_edge_websockets_active{app=\"shop\",target=\"inst-a\"} 0",
  )
  assert string.contains(
    metrics(),
    "gooey_edge_websockets_total{app=\"shop\",target=\"inst-a\"} 2",
  )
}

// ------------------------------------------------------------ helpers

fn open(
  ports: support.Ports,
  headers: List(#(String, String)),
) -> #(Ws, List(#(String, String))) {
  let assert Ok(#(conn, response_headers)) =
    ws_open(ports.https, "shop.example.com", "/ws", headers)
  #(conn, response_headers)
}

fn set_cookies(headers: List(#(String, String))) -> List(String) {
  list.filter_map(headers, fn(h) {
    case h.0 == "set-cookie" {
      True -> Ok(h.1)
      False -> Error(Nil)
    }
  })
}

fn affinity_cookie(headers: List(#(String, String))) -> String {
  let assert Ok(c) =
    list.find(set_cookies(headers), fn(c) {
      string.starts_with(c, "gooey_affinity=")
    })
  c
}

fn cookie_value(set_cookie: String) -> String {
  let assert Ok(#(pair, _)) = string.split_once(set_cookie, ";")
  let assert Ok(#(_, value)) = string.split_once(pair, "=")
  value
}

fn flip(value: String) -> String {
  case string.pop_grapheme(value) {
    Ok(#("A", rest)) -> "B" <> rest
    Ok(#(_, rest)) -> "A" <> rest
    Error(Nil) -> value
  }
}

fn has_target(id: String) -> Bool {
  list.any(table_targets("shop", 8080), fn(t) { t.0 == id })
}

fn ws_open(
  port: Int,
  host: String,
  path: String,
  headers: List(#(String, String)),
) -> Result(#(Ws, List(#(String, String))), String) {
  ffi_ws_open(port, host, host, path, headers)
}

@external(erlang, "edge_proxy_test_ffi", "ws_open")
fn ffi_ws_open(
  port: Int,
  sni: String,
  host: String,
  path: String,
  headers: List(#(String, String)),
) -> Result(#(Ws, List(#(String, String))), String)

fn send(conn: Ws, text: String) -> Nil {
  ws_send(conn, text)
}

@external(erlang, "edge_proxy_test_ffi", "ws_send")
fn ws_send(conn: Ws, text: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "ws_recv")
fn recv(conn: Ws, timeout: Int) -> Event

@external(erlang, "edge_proxy_test_ffi", "ws_close")
fn close(conn: Ws) -> Nil

@external(erlang, "edge_proxy_test_ffi", "ws_down")
fn ws_down(conn: Ws, timeout: Int) -> Bool

@external(erlang, "edge_proxy_test_ffi", "ws_count")
fn ws_count(target: String) -> Int

@external(erlang, "edge_proxy_test_ffi", "going_away_closes")
fn going_away_closes() -> Int

@external(erlang, "edge_proxy_test_ffi", "table_targets")
fn table_targets(app: String, port: Int) -> List(#(String, String, Int))

@external(erlang, "edge_proxy_test_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "timer", "sleep")
fn sleep(ms: Int) -> a

@external(erlang, "edge_proxy_test_ffi", "metrics")
fn metrics_bits() -> BitArray

fn metrics() -> String {
  support.text(metrics_bits())
}
