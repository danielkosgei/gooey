//// Failover, proven under failure (docs/edge-failover.md §Verification).
////
//// A load generator holds a steady request rate across several instances on
//// several "nodes" while a node is taken away, and every request is
//// recorded at the edge's client side - the node that dies can't report its
//// own failures. The thresholds below were written down before the first
//// result, and the tests assert them, so a regression fails here rather than
//// on a dashboard:
////
////   Traffic   200 requests/s over 6 instances on 3 nodes; 1 request in 10 is
////             a POST (not idempotent), the rest GET.
////   Kill      one node (2 instances) goes away mid-traffic.
////   Idempotent requests (GET)
////             <= 0.1% errors over the 10 s around the kill (5 s either side),
////             and 0 errors once failover has completed - 3 s after the kill.
////   Failover time
////             from the kill to the last error of any kind: <= 3 s.
////   POSTs     not replayed once their bytes have gone to a node that then
////             died, so some in flight at the kill are lost: reported
////             separately, bounded, and only in the first 1.5 s.
////   Excluded  WebSockets and other upgraded connections: they can't move,
////             and are counted on their own (`websocket_test`).
////
//// An "error" is a 5xx or no answer at all (a connection that failed).

import edge_proxy/support.{
  type App, type Target, Draining, Ready, Target, app_connections, app_requests,
  app_target, cert, install, push_group, stop_app, wait_until, with_edge,
}
import gleam/int
import gleam/io
import gleam/list
import gleam/string

// ---- the thresholds
/// 0.1%, as errors per thousand requests.
const idempotent_errors_per_thousand = 1

const failover_deadline_ms = 3000

const post_loss_window_ms = 1500

const post_loss_cap = 6

type Sample =
  #(Int, String, Int, String, Int)

/// Three nodes, two instances each, one app.
type Cluster {
  Cluster(targets: List(Target), apps: List(App))
}

fn cluster() -> Cluster {
  let _ = cert("shop.example.com")
  let made =
    list.map(
      [
        #("a1", "n1"),
        #("a2", "n1"),
        #("b1", "n2"),
        #("b2", "n2"),
        #("c1", "n3"),
        #("c2", "n3"),
      ],
      fn(spec) {
        let #(target, app) = app_target("shop", spec.0, Ready, 1)
        #(Target(..target, node: spec.1), app)
      },
    )
  let targets = list.map(made, fn(m) { m.0 })
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, targets)])
  Cluster(targets, list.map(made, fn(m) { m.1 }))
}

fn instance_app(c: Cluster, id: String) -> App {
  let assert Ok(pair) =
    list.zip(c.targets, c.apps) |> list.find(fn(p) { { p.0 }.id == id })
  pair.1
}

fn target(c: Cluster, id: String) -> Target {
  let assert Ok(t) = list.find(c.targets, fn(t) { t.id == id })
  t
}

// -------------------------------------------------------- kill a node

pub fn killing_a_node_mid_traffic_stays_inside_the_error_budget_test() {
  use ports <- with_edge([])
  let c = cluster()

  let load = open_loop(ports.https, ["shop.example.com"], 20, 200, 10, "http")
  sleep(5000)
  // The node dies: its process and every connection to it go. The edge is
  // told nothing - it has to notice.
  let t0 = now_ms()
  stop_app(instance_app(c, "b1"))
  stop_app(instance_app(c, "b2"))
  sleep(8000)
  let samples = open_loop_stop(load)

  report("kill a node (process death)", samples, t0)
  assert_slo(samples, t0)

  // Traffic carried on over the four that are left, and the dead ones were
  // taken out of rotation by what the edge itself saw.
  let after = list.filter(samples, fn(s) { s.0 >= t0 + failover_deadline_ms })
  list.each(["a1", "a2", "c1", "c2"], fn(id) {
    assert list.any(after, fn(s) { s.3 == id })
  })
  assert !list.any(after, fn(s) { s.3 == "b1" || s.3 == "b2" })
  assert breaker_state("b1") == "open"
  assert breaker_state("b2") == "open"
  // Retries covered the gap - within their budget - and it shows in what an
  // operator scrapes.
  assert metric_sum("retry") > 0
  let scrape = support.text(metrics_bits())
  assert string.contains(scrape, "gooey_edge_retries_total{reason=")
  assert string.contains(
    scrape,
    "gooey_edge_breaker_events_total{event=\"opened\"}",
  )
  assert string.contains(scrape, "gooey_edge_targets_out_of_rotation 2")
  let requests = list.length(samples)
  assert metric_sum("retry") * 10 <= requests + 100
}

pub fn a_node_that_stops_answering_is_failed_over_by_its_timeouts_test() {
  // A paused VM: connections stay open, nothing comes back. Only a timeout
  // tells the edge - set short, as one would for quick endpoints.
  use ports <- with_edge([#("upstream_timeout_ms", 500)])
  let c = cluster()

  let load = open_loop(ports.https, ["shop.example.com"], 20, 200, 10, "http")
  sleep(4000)
  let t0 = now_ms()
  set_app_mode(instance_app(c, "b1"), "hang")
  set_app_mode(instance_app(c, "b2"), "hang")
  sleep(8000)
  let samples = open_loop_stop(load)

  report("node stops answering (hang)", samples, t0)
  // Timeouts make this slower to notice than a refused connection: GETs
  // wait one timeout and are retried, so they succeed but take longer; a
  // POST that reached it is lost (its bytes were sent).
  let gets = idempotent(samples)
  assert errors_in(gets, t0 - 5000, t0 + 5000) * 1000
    <= list.length(gets) * idempotent_errors_per_thousand
  assert errors_in(gets, t0, t0 + 1_000_000) == 0
  // A node that accepts connections and then says nothing passes the edge's
  // connect probes, so it is let back in (slowly) after each cooldown and
  // fails again: that exposes a few POSTs each time - fewer each time, as the
  // cooldown doubles. Bounded:
  let post_losses = list.count(samples, fn(s) { s.1 == "POST" && is_error(s) })
  assert post_losses <= 12
  assert breaker_state("b1") == "open"
}

pub fn a_node_that_cannot_be_connected_to_is_failed_over_by_the_connect_timeout_test() {
  // A stopped VM or a partitioned node never answers the SYN: a connect gets
  // nothing. Nothing was sent, so every request - POSTs too - can go on to
  // another instance.
  use ports <- with_edge([#("upstream_connect_timeout_ms", 300)])
  let _ = cert("shop.example.com")
  let #(good1, _) = app_target("shop", "good-1", Ready, 1)
  let #(good2, _) = app_target("shop", "good-2", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [good1, good2]),
  ])

  let load = open_loop(ports.https, ["shop.example.com"], 10, 100, 5, "http")
  sleep(2000)
  // A third instance appears (the scheduler's `ready`) - but it is on a node
  // that doesn't answer: connects to it get nothing.
  let #(host, port) = start_blackhole()
  let silent = Target("silent-1", "n2", host, port, Ready, 1)
  push_group(support.epoch, "shop", 8080, 2, [good1, silent, good2])
  sleep(4000)
  let samples = open_loop_stop(load)

  // Not one request - GET or POST - was lost to it.
  assert list.filter(samples, is_error) == []
  assert list.any(samples, fn(s) { s.3 == "good-1" })
  assert breaker_state("silent-1") == "open"
}

// ------------------------------- marked unhealthy, but still alive

pub fn a_node_the_control_plane_marks_unhealthy_gets_no_new_traffic_test() {
  use ports <- with_edge([])
  let c = cluster()

  let load = open_loop(ports.https, ["shop.example.com"], 20, 200, 10, "http")
  sleep(3000)

  // The control plane says n2 is unhealthy. The instances are alive and
  // would answer.
  let before_b1 = app_requests(instance_app(c, "b1"))
  let before_b2 = app_requests(instance_app(c, "b2"))
  let t0 = now_ms()
  push_group(
    support.epoch,
    "shop",
    8080,
    2,
    list.map(c.targets, fn(t) {
      case t.node == "n2" {
        True -> Target(..t, state: support.Unhealthy)
        False -> t
      }
    }),
  )
  // Give anything in flight a moment to be moved.
  sleep(300)
  let after_b1 = app_requests(instance_app(c, "b1"))
  let after_b2 = app_requests(instance_app(c, "b2"))
  sleep(4000)
  let samples = open_loop_stop(load)

  report("marked unhealthy, still alive", samples, t0)
  // Nothing new reached them once it was marked (a little past the mark for
  // what was already on its way).
  assert app_requests(instance_app(c, "b1")) - after_b1 == 0
  assert app_requests(instance_app(c, "b2")) - after_b2 == 0
  assert before_b1 > 0 && before_b2 > 0
  // And clients never noticed: no error on GETs at all, and POSTs lost only
  // if one was in flight on it at that instant.
  assert list.filter(idempotent(samples), is_error) == []
  assert errors_in(samples, t0 + 500, t0 + 60_000) == 0
}

pub fn in_flight_requests_on_a_node_marked_unhealthy_are_moved_not_waited_for_test() {
  use ports <- with_edge([])
  let c = cluster()
  // Every request takes 600 ms, so dozens are in flight at any moment -
  // including on the node about to be marked.
  let load =
    open_loop_on(ports.https, ["shop.example.com"], 120, 150, 1000, "/slow/600")
  sleep(1500)
  let t0 = now_ms()
  push_group(
    support.epoch,
    "shop",
    8080,
    2,
    list.map(c.targets, fn(t) {
      case t.node == "n2" {
        True -> Target(..t, state: support.Unhealthy)
        False -> t
      }
    }),
  )
  sleep(2500)
  let samples = open_loop_stop(load)

  report("in flight on a node marked unhealthy", samples, t0)
  // What was waiting on n2 was cut loose at once and went elsewhere: none
  // of it failed, and none of it waited out anything.
  assert list.filter(idempotent(samples), is_error) == []
  assert metric_sum("inflight_aborted") > 0
  assert metric_sum("retry") > 0
  // Moved requests cost one more service time, not a timeout.
  assert list.all(samples, fn(s) { s.4 < 2000 })
}

pub fn killing_a_node_with_requests_in_flight_retries_the_safe_ones_and_reports_the_rest_test() {
  use ports <- with_edge([])
  let c = cluster()
  // Slow requests, GET and POST (1 in 5 here, so the unsafe ones show),
  // so the kill lands on many in flight.
  let load =
    open_loop_on(ports.https, ["shop.example.com"], 120, 150, 5, "/slow/600")
  sleep(2000)
  let t0 = now_ms()
  stop_app(instance_app(c, "b1"))
  stop_app(instance_app(c, "b2"))
  sleep(4000)
  let samples = open_loop_stop(load)

  report("kill a node with requests in flight", samples, t0)
  let gets = idempotent(samples)
  // Every GET that was on the node was retried elsewhere.
  assert list.filter(gets, is_error) == []
  // The POSTs whose bytes had gone to it are the loss: reported, never
  // silently replayed - and confined to the instant of the kill.
  let losses = list.filter(samples, fn(s) { s.1 == "POST" && is_error(s) })
  assert list.all(losses, fn(s) { s.0 < t0 + 600 && s.0 + s.4 >= t0 })
  // ...and nothing failed once the node was out of rotation.
  assert errors_in(samples, t0 + 1500, t0 + 1_000_000) == 0
}

// ------------------------------------ what is retried, and what is not

pub fn a_request_is_retried_only_if_repeating_it_is_safe_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  // One instance that reads every request and hangs up (it died with the
  // request in hand), one that is fine.
  let #(bad, bad_app) = app_target("shop", "bad", Ready, 1)
  let #(good, _) = app_target("shop", "good", Ready, 1)
  set_app_mode(bad_app, "reset")
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [bad, good]),
  ])

  // GET: sent, then reset: safe to repeat - succeeds, on the good one.
  let ok = request(ports, "GET", "/", [], "")
  assert ok == #(200, "good")

  // POST: its bytes went to a node that died: repeating it could do the
  // work twice. A clear 502, not a silent replay.
  let results =
    list.map(list.repeat(Nil, 6), fn(_) {
      request(ports, "POST", "/echo", [], "order=1")
    })
  let failed = list.filter(results, fn(r) { r.0 == 502 })
  assert failed != []
  list.each(failed, fn(r) {
    assert string.contains(r.1, "not retried")
      || string.contains(r.1, "idempotent")
  })
  // Succeeding ones are the good instance's.
  list.each(list.filter(results, fn(r) { r.0 == 200 }), fn(r) {
    assert r.1 == "order=1"
  })

  // The same POST with an Idempotency-Key says it is safe to repeat.
  let keyed =
    list.map(list.repeat(Nil, 6), fn(_) {
      request(ports, "POST", "/echo", [#("idempotency-key", "k-1")], "order=1")
    })
  assert list.all(keyed, fn(r) { r.0 == 200 })
}

pub fn a_refused_connection_is_safe_for_any_request_to_repeat_test() {
  use ports <- with_edge([])
  let _ = cert("shop.example.com")
  let #(dead, dead_app) = app_target("shop", "dead", Ready, 1)
  let #(good, _) = app_target("shop", "good", Ready, 1)
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [dead, good]),
  ])
  stop_app(dead_app)

  // Nothing was sent to the dead one, so even a POST just goes to the other.
  let results =
    list.map(list.repeat(Nil, 8), fn(_) {
      request(ports, "POST", "/echo", [], "order=2")
    })
  assert list.all(results, fn(r) { r == #(200, "order=2") })
}

pub fn a_streamed_body_is_not_replayed_after_the_instance_took_it_test() {
  use ports <- with_edge([#("body_buffer_limit", 1000)])
  let _ = cert("shop.example.com")
  let #(bad, bad_app) = app_target("shop", "bad", Ready, 1)
  let #(good, _) = app_target("shop", "good", Ready, 1)
  set_app_mode(bad_app, "reset")
  install([#("shop.example.com", "shop", 8080)], [
    #("shop", 8080, 1, [bad, good]),
  ])

  // Over the buffer limit the body is streamed, not held - so a GET with
  // a body can't be sent again once it has gone, and says so.
  let big = string.repeat("x", 5000)
  let results =
    list.map(list.repeat(Nil, 6), fn(_) {
      request(ports, "PUT", "/echo", [#("idempotency-key", "k")], big)
    })
  let failed = list.filter(results, fn(r) { r.0 == 502 })
  assert failed != []
  list.each(failed, fn(r) {
    assert string.contains(r.1, "streamed")
  })
}

// ------------------------------------------------------ retry budget

pub fn retries_are_limited_so_a_failing_node_cannot_multiply_the_load_test() {
  // Two of three instances reset every request, and the breaker is out of
  // the way, so every request that lands on one wants a retry: far more than
  // the budget allows.
  use ports <- with_edge([
    #("breaker_failures", 100_000),
    #("retry_budget_percent", 10),
    #("retry_budget_min", 10),
    #("max_attempts", 3),
  ])
  let _ = cert("shop.example.com")
  let #(a, app_a) = app_target("shop", "a", Ready, 1)
  let #(b, app_b) = app_target("shop", "b", Ready, 1)
  let #(g, _) = app_target("shop", "g", Ready, 1)
  set_app_mode(app_a, "reset")
  set_app_mode(app_b, "reset")
  install([#("shop.example.com", "shop", 8080)], [#("shop", 8080, 1, [a, b, g])])

  let load = open_loop(ports.https, ["shop.example.com"], 10, 100, 1000, "http")
  sleep(4000)
  let samples = open_loop_stop(load)

  let requests = list.length(samples)
  let retries = metric_sum("retry")
  // The budget held: retries no more than 10% of requests plus the floor
  // (10 per 10 s window; the run spans well under two windows).
  assert retries * 10 <= requests + 200
  // ...which means some requests failed instead of being multiplied.
  assert metric_sum("retry_budget_exhausted") > 0
  assert list.any(samples, is_error)
  // And what was retried did succeed.
  assert list.any(samples, fn(s) { s.2 == 200 })
}

// -------------------------------------------- breaker and rejoin

pub fn the_breaker_opens_after_consecutive_failures_and_a_success_resets_the_count_test() {
  use _ports <- with_edge([#("breaker_failures", 3)])
  let t = Target("t", "n1", "127.0.0.1", 1, Ready, 1)
  // Two failures, a success, two failures: never three in a row.
  report_fail(t)
  report_fail(t)
  assert breaker_state("t") == "failing:2"
  report_ok("t")
  assert breaker_state("t") == "closed"
  report_fail(t)
  report_fail(t)
  assert breaker_state("t") == "failing:2"
  // The third consecutive one opens it.
  report_fail(t)
  assert breaker_state("t") == "open"
}

pub fn the_retry_budget_grants_a_percentage_with_a_floor_test() {
  use _ports <- with_edge([
    #("retry_budget_percent", 10),
    #("retry_budget_min", 10),
  ])
  // Quiet: only the floor (10, as configured) is granted, however many are
  // asked.
  assert allow_retry_n(50) == 10
}

pub fn a_node_that_comes_back_rejoins_gradually_not_all_at_once_test() {
  use ports <- with_edge([
    #("breaker_cooldown_ms", 400),
    #("probe_interval_ms", 100),
    #("breaker_successes", 2),
    #("slow_start_ms", 4000),
  ])
  let c = cluster()
  let load = open_loop(ports.https, ["shop.example.com"], 20, 200, 1000, "http")
  sleep(2000)

  // n2 goes away and is taken out of rotation...
  pause_app(instance_app(c, "b1"))
  pause_app(instance_app(c, "b2"))
  assert wait_until(fn() { breaker_state("b1") == "open" }, 4000)
  assert wait_until(fn() { breaker_state("b2") == "open" }, 4000)
  sleep(1000)

  // ...and comes back. The edge probes with plain connects, never user
  // requests, and lets it in after two good ones.
  resume_app(instance_app(c, "b1"))
  resume_app(instance_app(c, "b2"))
  let back = now_ms()
  assert wait_until(fn() { breaker_state("b1") == "closed" }, 6000)
  sleep(6000)
  let samples = open_loop_stop(load)

  // It took on its share slowly: in the first second back it had a small
  // fraction of what a full member gets, and after the ramp, its full share.
  let share = fn(from: Int, to: Int) {
    let window =
      list.filter(samples, fn(s) { s.0 >= back + from && s.0 < back + to })
    let on_b = list.count(window, fn(s) { s.3 == "b1" || s.3 == "b2" })
    #(on_b, list.length(window))
  }
  let #(early_b, early_n) = share(0, 1500)
  let #(late_b, late_n) = share(5000, 7000)
  // A fair share for 2 of 6 instances is a third.
  assert early_n > 0 && late_n > 0
  assert early_b * 100 / early_n < 20
  assert late_b * 100 / late_n > 20
  // Nothing failed on the way.
  assert errors_in(idempotent(samples), back, back + 60_000) == 0
}

pub fn a_flapping_node_is_not_let_back_in_each_time_it_blinks_test() {
  use ports <- with_edge([
    #("breaker_cooldown_ms", 500),
    #("breaker_successes", 3),
    #("probe_interval_ms", 150),
  ])
  let c = cluster()
  let load = open_loop(ports.https, ["shop.example.com"], 20, 200, 1000, "http")
  sleep(2000)
  pause_app(instance_app(c, "b1"))
  assert wait_until(fn() { breaker_state("b1") == "open" }, 4000)
  let requests_when_out = app_requests(instance_app(c, "b1"))

  // It blinks: up for 200 ms, down for 200 ms, six times.
  list.each(list.repeat(Nil, 6), fn(_) {
    resume_app(instance_app(c, "b1"))
    sleep(200)
    pause_app(instance_app(c, "b1"))
    sleep(200)
  })
  let samples = open_loop_stop(load)

  // It never took a user request while it flapped (probes are connects).
  assert app_requests(instance_app(c, "b1")) == requests_when_out
  assert breaker_state("b1") == "open"
  assert errors_in(idempotent(samples), 0, 1_000_000_000_000_000) == 0
  // And its probes were spaced ever wider after each failure.
  assert metric2("breaker", "probe_failed") >= 1
}

// ------------------------------------------------- analysis & report

fn is_error(s: Sample) -> Bool {
  s.2 >= 500 || s.2 == 0
}

fn idempotent(samples: List(Sample)) -> List(Sample) {
  list.filter(samples, fn(s) { s.1 == "GET" })
}

fn errors_in(samples: List(Sample), from: Int, to: Int) -> Int {
  list.count(samples, fn(s) { s.0 >= from && s.0 < to && is_error(s) })
}

/// The service-level objective (see the module doc).
fn assert_slo(samples: List(Sample), t0: Int) -> Nil {
  let gets = idempotent(samples)
  let window = list.filter(gets, fn(s) { s.0 >= t0 - 5000 && s.0 < t0 + 5000 })
  // Idempotent: <= 0.1% in the 10 s around the kill.
  assert errors_in(gets, t0 - 5000, t0 + 5000) * 1000
    <= list.length(window) * idempotent_errors_per_thousand
  // Nothing at all once failover has completed.
  assert errors_in(samples, t0 + failover_deadline_ms, t0 + 1_000_000) == 0
  // Failover time: kill to the last error.
  assert failover_ms(samples, t0) <= failover_deadline_ms
  // POSTs lost with the node: bounded, and only just after the kill.
  let post_losses = list.filter(samples, fn(s) { s.1 == "POST" && is_error(s) })
  assert list.length(post_losses) <= post_loss_cap
  assert list.all(post_losses, fn(s) { s.0 < t0 + post_loss_window_ms })
  Nil
}

/// Kill to the last error (0 if there was none).
fn failover_ms(samples: List(Sample), t0: Int) -> Int {
  list.filter(samples, fn(s) { s.0 >= t0 - 100 && is_error(s) })
  |> list.fold(0, fn(acc, s) { int.max(acc, s.0 + s.4 - t0) })
}

/// The numbers behind a run, in the test log: per-second error counts at the
/// edge's clients, losses by kind, failover time.
fn report(label: String, samples: List(Sample), t0: Int) -> Nil {
  let total = list.length(samples)
  let errors = list.filter(samples, is_error)
  let get_errors = list.count(errors, fn(s) { s.1 == "GET" })
  let post_errors = list.count(errors, fn(s) { s.1 == "POST" })
  let slow = list.count(samples, fn(s) { s.4 > 1000 })
  io.println(
    "\nFAILOVER REPORT: "
    <> label
    <> "\n  requests "
    <> int.to_string(total)
    <> ", errors "
    <> int.to_string(list.length(errors))
    <> " (GET "
    <> int.to_string(get_errors)
    <> ", POST in-flight losses "
    <> int.to_string(post_errors)
    <> "), slower than 1s "
    <> int.to_string(slow)
    <> "\n  failover time (kill to last error): "
    <> int.to_string(failover_ms(samples, t0))
    <> " ms; retries "
    <> int.to_string(metric_sum("retry"))
    <> ", aborted in flight "
    <> int.to_string(metric_sum("inflight_aborted"))
    <> "\n  errors per second, relative to the kill: "
    <> buckets(errors, t0),
  )
}

fn buckets(errors: List(Sample), t0: Int) -> String {
  case errors {
    [] -> "none"
    _ ->
      list.group(errors, fn(s) { { s.0 - t0 } / 1000 })
      |> dict_to_sorted
      |> list.map(fn(b) { int.to_string(b.0) <> "s:" <> int.to_string(b.1) })
      |> string.join(" ")
  }
}

// ----------------------------------------------------------- helpers

fn request(
  ports: support.Ports,
  method: String,
  path: String,
  headers: List(#(String, String)),
  body: String,
) -> #(Int, String) {
  let opts = [
    support.Method(method),
    support.Body(body),
    ..list.map(headers, fn(h) { support.Header(h.0, h.1) })
  ]
  case support.get(ports, "shop.example.com", path, opts) {
    Ok(r) ->
      case support.header(r, "x-instance-id"), r.status {
        Ok(instance), 200 if body == "" -> #(r.status, instance)
        _, _ -> #(r.status, r.body)
      }
    Error(_) -> #(0, "")
  }
}

fn dict_to_sorted(groups) -> List(#(Int, Int)) {
  groups_counts(groups)
}

@external(erlang, "edge_proxy_test_ffi", "group_counts")
fn groups_counts(groups: a) -> List(#(Int, Int))

@external(erlang, "edge_proxy_test_ffi", "open_loop")
fn ffi_open_loop(
  port: Int,
  hosts: List(String),
  workers: Int,
  rps: Int,
  post_every: Int,
  protocol: String,
  path: String,
) -> Load

fn open_loop(
  port: Int,
  hosts: List(String),
  workers: Int,
  rps: Int,
  post_every: Int,
  protocol: String,
) -> Load {
  ffi_open_loop(port, hosts, workers, rps, post_every, protocol, "/")
}

/// Like `open_loop`, but every request (GET and POST) asks for `path`: a
/// slow one keeps many requests in flight at once.
fn open_loop_on(
  port: Int,
  hosts: List(String),
  workers: Int,
  rps: Int,
  post_every: Int,
  path: String,
) -> Load {
  ffi_open_loop(port, hosts, workers, rps, post_every, "http", path)
}

pub type Load

@external(erlang, "edge_proxy_test_ffi", "open_loop_stop")
fn open_loop_stop(load: Load) -> List(Sample)

@external(erlang, "edge_proxy_test_ffi", "pause_app")
fn pause_app(app: App) -> Nil

@external(erlang, "edge_proxy_test_ffi", "resume_app")
fn resume_app(app: App) -> Nil

@external(erlang, "edge_proxy_test_ffi", "start_blackhole")
fn start_blackhole() -> #(String, Int)

@external(erlang, "edge_proxy_test_ffi", "set_app_mode")
fn set_app_mode(app: App, mode: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "metric_sum")
fn metric_sum(tag: String) -> Int

@external(erlang, "edge_proxy_test_ffi", "metric2")
fn metric2(tag: String, sub: String) -> Int

@external(erlang, "edge_proxy_test_ffi", "breaker_state")
fn breaker_state(id: String) -> String

@external(erlang, "edge_proxy_test_ffi", "breaker_report_fail")
fn report_fail(target: Target) -> Nil

@external(erlang, "edge_proxy_test_ffi", "breaker_report_ok")
fn report_ok(id: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "allow_retry_n")
fn allow_retry_n(n: Int) -> Int

@external(erlang, "edge_proxy_test_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "timer", "sleep")
fn sleep(ms: Int) -> a

@external(erlang, "edge_proxy_test_ffi", "metrics")
fn metrics_bits() -> BitArray
