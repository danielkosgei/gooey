//// Routing, end to end, with several apps deployed at once and while a
//// deploy is in progress: a real Postgres, the real gateway, a real edge
//// proxy (running in this VM, subscribed to that gateway) and fake app
//// instances that say which app and instance answered.
////
//// Deploys are driven through the same persistence functions the real
//// ones call - `instances.create`, `update_status` (`Starting` ->
//// `Running` once healthy; the old instances to `Draining` at cutover:
//// `deploy.gleam`'s `drain_old_instances`), `update_release` (a hot
//// upgrade becoming permanent, a rollback: `hot_rollout.gleam`) - so what
//// is exercised is the real path from a state change in the database to
//// the next request at the edge, not a stand-in for it. (Actually booting
//// VMs needs Firecracker; see docs/edge-routing.md §Verification.)
////
//// Fixtures are committed rather than rolled back - the gateway and the
//// edge read them from their own connections - under random names, and
//// deleted afterwards.

import control_plane/certs/sealed
import control_plane/clustering/health
import control_plane/clustering/node_connector.{
  type ConnectionState, Backoff, Connected,
}
import control_plane/edge/gateway
import control_plane/edge/routing
import control_plane/persistence/applications
import control_plane/persistence/db
import control_plane/persistence/domains
import control_plane/persistence/ids.{type ApplicationId, type NodeId}
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/organizations
import control_plane/persistence/placements
import control_plane/persistence/projects
import control_plane/persistence/regions
import control_plane/persistence/releases
import control_plane/persistence/routing_signal
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/time/duration
import gleam/time/timestamp
import pog
import youid/uuid

const seal_key = <<"0123456789abcdef0123456789abcdef":utf8>>

// ------------------------------------------------------------------ tests

pub fn several_apps_deployed_at_once_each_get_only_their_own_traffic_test() {
  use w <- with_world(1000)
  // shop x2, blog x1, api x3, all running.
  let shop =
    list.map([1, 2], fn(_) { add_instance(w, "shop", instances.Running) })
  let blog = list.map([1], fn(_) { add_instance(w, "blog", instances.Running) })
  let api =
    list.map([1, 2, 3], fn(_) { add_instance(w, "api", instances.Running) })
  wait_for_ready(w, "shop", 2)
  wait_for_ready(w, "blog", 1)
  wait_for_ready(w, "api", 3)

  // Mixed traffic, over HTTP/1.1 and HTTP/2 both.
  list.each(["http", "http2"], fn(protocol) {
    let load = hammer(w.https, hosts(w), 12, protocol)
    process.sleep(1500)
    let samples = hammer_stop(load)
    assert list.length(samples) > 200
    // Every request answered, by an instance of the app its host names.
    assert list.filter(samples, fn(s) { s.1 != 200 }) == []
    let known = known_instances(w)
    list.each(samples, fn(s) {
      let #(_, _, host, instance) = s
      assert list.contains(dict_get(known, host), instance)
    })
    // And each instance of the apps with several did get some.
    list.each([#("shop", shop), #("api", api), #("blog", blog)], fn(entry) {
      list.each(entry.1, fn(i) {
        assert list.any(samples, fn(s) { s.3 == i.id })
      })
    })
  })
}

/// A cold rolling deploy of one app, under load on all of them. Every
/// request is answered; none reaches the new instances before they are
/// healthy (they hang up on anyone who tries) or the old ones once they
/// drain; and the edge follows each change within a moment.
pub fn a_rolling_cold_deploy_reaches_the_edge_and_drops_nothing_test() {
  use w <- with_world(1000)
  let old1 = add_instance(w, "shop", instances.Running)
  let old2 = add_instance(w, "shop", instances.Running)
  let _ = add_instance(w, "blog", instances.Running)
  let _ = add_instance(w, "api", instances.Running)
  let _ = add_instance(w, "api", instances.Running)
  wait_for_ready(w, "shop", 2)

  let load = hammer(w.https, hosts(w), 12, "http")
  process.sleep(400)

  // The scheduler starts the new release's instances: `starting` rows, and
  // apps that aren't listening yet.
  let new1 = add_instance(w, "shop", instances.Starting)
  let new2 = add_instance(w, "shop", instances.Starting)
  set_app_mode(new1.handle, "down")
  set_app_mode(new2.handle, "down")
  assert wait_until(
    fn() { states(w, "shop") |> count_state("starting") == 2 },
    3000,
  )
  process.sleep(400)

  // They pass their health check: the scheduler marks them running.
  set_app_mode(new1.handle, "normal")
  set_app_mode(new2.handle, "normal")
  let marked_running = now_ms()
  let assert Ok(_) =
    instances.update_status(w.db, new1.db_id, instances.Running)
  let assert Ok(_) =
    instances.update_status(w.db, new2.db_id, instances.Running)
  assert wait_until(
    fn() { states(w, "shop") |> count_state("ready") == 4 },
    3000,
  )
  let ready_lag = now_ms() - marked_running
  assert ready_lag < 1500
  process.sleep(400)

  // Cutover: the old instances drain.
  let assert Ok(_) =
    instances.update_status(w.db, old1.db_id, instances.Draining)
  let assert Ok(_) =
    instances.update_status(w.db, old2.db_id, instances.Draining)
  assert wait_until(
    fn() {
      let s = states(w, "shop")
      count_state(s, "draining") == 0 && count_state(s, "ready") == 2
    },
    3000,
  )
  let drained_at = now_ms()
  process.sleep(400)

  // Their VMs are stopped.
  stop_app(old1.handle)
  stop_app(old2.handle)
  let assert Ok(_) =
    instances.update_status(w.db, old1.db_id, instances.Stopped)
  let assert Ok(_) =
    instances.update_status(w.db, old2.db_id, instances.Stopped)
  process.sleep(600)

  let samples = hammer_stop(load)
  assert list.length(samples) > 200
  assert list.filter(samples, fn(s) { s.1 != 200 }) == []
  let known = known_instances(w)
  list.each(samples, fn(s) {
    assert list.contains(dict_get(known, s.2), s.3)
  })
  // Nothing reached the new instances before the scheduler said they were
  // ready (the margin: the edge needs a moment to hear it)...
  assert list.filter(samples, fn(s) {
      s.0 < marked_running - 5 && { s.3 == new1.id || s.3 == new2.id }
    })
    == []
  // ...and nothing started after the old ones drained went to them (the
  // margin: timestamps are milliseconds, see edge-proxy's rolling_test).
  assert list.filter(samples, fn(s) {
      s.0 > drained_at + 5 && { s.3 == old1.id || s.3 == old2.id }
    })
    == []
  // The new instances took over.
  assert list.any(samples, fn(s) { s.0 >= drained_at && s.3 == new1.id })
  assert list.any(samples, fn(s) { s.0 >= drained_at && s.3 == new2.id })
  // Nothing was ever a 502/503 as far as the edge is concerned.
  assert metric_error(502) == 0
  assert metric_error(503) == 0
}

/// A hot upgrade keeps the instance and changes the release it runs
/// (`instances.update_release`, when the upgrade becomes permanent); a
/// rollback changes it back. WebSockets held open through both must not
/// notice, and must stay on their instance throughout.
pub fn websockets_survive_a_hot_upgrade_and_rollback_and_stay_on_one_instance_test() {
  use w <- with_world(1000)
  let a = add_instance(w, "shop", instances.Running)
  let b = add_instance(w, "shop", instances.Running)
  wait_for_ready(w, "shop", 2)
  let v1 = release_of(w, "shop", 1)
  let v2 = new_release(w, "shop")

  let sockets =
    list.map(list.repeat(Nil, 20), fn(_) {
      let assert Ok(#(conn, headers)) =
        ws_open(w.https, host_of(w, "shop"), "/ws", [])
      let assert Ok(instance) = list.key_find(headers, "x-instance-id")
      #(conn, instance)
    })
  assert list.count(sockets, fn(s) { s.1 == a.id }) == 10

  // For `soak_seconds` (GOOEY_EDGE_SOAK_SECONDS; the default is short for
  // CI, set it to a few hundred for a long soak): every socket pings every
  // ~50ms, while a and b are upgraded to release 2 and rolled back to 1,
  // over and over.
  let deadline = now_ms() + soak_seconds() * 1000
  soak(w, sockets, [a, b], v1.id, v2.id, deadline, 0)

  // Nobody was disconnected, nobody was told to go away, and the targets
  // were never removed.
  assert metric_closed("going_away") == 0
  assert states(w, "shop") |> count_state("ready") == 2
  list.each(sockets, fn(s) { ws_close(s.0) })
}

fn soak(
  w: World,
  sockets: List(#(Ws, String)),
  shop: List(Inst),
  v1: ids.ReleaseId,
  v2: ids.ReleaseId,
  deadline: Int,
  round: Int,
) -> Nil {
  case now_ms() >= deadline {
    True -> Nil
    False -> {
      // Every ~second, flip the release of both instances: 1 -> 2 -> 1...
      case round % 20 == 0 {
        True -> {
          let target = case round / 20 % 2 == 0 {
            True -> v2
            False -> v1
          }
          list.each(shop, fn(i) {
            let assert Ok(_) = instances.update_release(w.db, i.db_id, target)
            Nil
          })
        }
        False -> Nil
      }
      list.each(sockets, fn(s) {
        ws_send(s.0, "ping " <> int.to_string(round))
        assert ws_recv(s.0, 5000)
          == Text(s.1 <> ":ping " <> int.to_string(round))
      })
      process.sleep(50)
      soak(w, sockets, shop, v1, v2, deadline, round + 1)
    }
  }
}

pub fn a_missed_doorbell_is_repaired_by_the_periodic_resync_test() {
  // The bell is only a hint; the gateway also looks on a timer.
  use w <- with_world(300)
  let a = add_instance(w, "shop", instances.Running)
  let _ = add_instance(w, "shop", instances.Running)
  wait_for_ready(w, "shop", 2)

  // Change the database without ringing (a raw statement: not through
  // the persistence functions that ring).
  let assert Ok(_) =
    pog.query("update instances set status = 'draining' where id = $1::uuid")
    |> pog.parameter(pog.text(a.id))
    |> pog.execute(w.db)

  assert wait_until(
    fn() {
      let s = states(w, "shop")
      count_state(s, "ready") == 1
      && !list.any(s, fn(t) { t.0 == a.id && t.1 == "ready" })
    },
    4000,
  )
}

pub fn a_restarted_gateway_is_resubscribed_to_and_its_new_updates_apply_test() {
  use w <- with_world(1000)
  let _ = add_instance(w, "shop", instances.Running)
  wait_for_ready(w, "shop", 1)
  let epoch_before = edge_epoch()

  // The control plane's gateway dies. The edge keeps serving what it has.
  kill_gateway()
  assert !gateway_alive()
  let load = hammer(w.https, [host_of(w, "shop")], 4, "http")
  process.sleep(600)

  // It comes back (new epoch); the edge finds it again on its own.
  start_gateway(w)
  assert wait_until(fn() { edge_epoch() != epoch_before }, 15_000)

  // A change made after that reaches the edge through the new gateway.
  let second = add_instance(w, "shop", instances.Running)
  assert wait_until(
    fn() {
      list.any(states(w, "shop"), fn(t) { t.0 == second.id && t.1 == "ready" })
    },
    5000,
  )
  let samples = hammer_stop(load)
  // Not one request failed across the outage.
  assert list.length(samples) > 50
  assert list.filter(samples, fn(s) { s.1 != 200 }) == []
}

/// A gateway that can't read the database must not hand an edge an empty
/// snapshot (which would *replace* what it has): it stays silent, and the
/// edge keeps serving.
pub fn a_gateway_that_cannot_read_the_database_leaves_the_edges_table_alone_test() {
  use w <- with_world(1000)
  let _ = add_instance(w, "shop", instances.Running)
  wait_for_ready(w, "shop", 1)
  assert edge_hosts() == 3

  // The gateway restarts onto a database that isn't there.
  kill_gateway()
  let unreachable = process.new_name("edge_flow_unreachable_db")
  let assert Ok(#(_, unreachable_pool)) =
    db.start_stoppable(db.config_from_env(unreachable) |> pog.port(1))
  start_gateway_on(w, unreachable)

  // The edge resubscribes to it, and gets no answer to replace anything
  // with: its table is exactly what it was.
  let load = hammer(w.https, [host_of(w, "shop")], 4, "http")
  process.sleep(3000)
  let samples = hammer_stop(load)
  assert edge_hosts() == 3
  assert wait_until(fn() { count_state(states(w, "shop"), "ready") == 1 }, 100)
  assert list.length(samples) > 50
  assert list.filter(samples, fn(s) { s.1 != 200 }) == []

  // A gateway that can read the database takes over normally.
  kill_gateway()
  start_gateway(w)
  let second = add_instance(w, "shop", instances.Running)
  assert wait_until(
    fn() {
      list.any(states(w, "shop"), fn(t) { t.0 == second.id && t.1 == "ready" })
    },
    10_000,
  )
  db.stop(unreachable_pool)
}

// ------------------------------------------------------ node health

/// The control plane records a node as unreachable (what the health actor does
/// when its connection drops). The edge takes its instances out of rotation
/// within a moment, nothing new reaches them though they are alive, and
/// clients don't notice.
pub fn a_node_marked_unreachable_is_taken_out_of_rotation_and_clients_dont_notice_test() {
  use w <- with_world(1000)
  let assert [n1, n2] = w.nodes
  let _ = add_instance_on(w, "shop", n1, instances.Running)
  let _ = add_instance_on(w, "shop", n1, instances.Running)
  let c = add_instance_on(w, "shop", n2, instances.Running)
  let d = add_instance_on(w, "shop", n2, instances.Running)
  wait_for_ready(w, "shop", 4)

  let load = open_loop(w.https, [host_of(w, "shop")], 20, 200, 10)
  process.sleep(1500)
  // They have been taking traffic.
  assert app_requests(c.handle) > 0 && app_requests(d.handle) > 0

  let marked = now_ms()
  let assert Ok(_) = nodes.update_health(w.db, n2, nodes.Unreachable)
  assert wait_until(
    fn() { count_state(states(w, "shop"), "unhealthy") == 2 },
    3000,
  )
  // The edge learned it within a moment of the database changing.
  assert now_ms() - marked < 1500

  // Nothing new goes to them (a little past the mark for what was already
  // on its way)...
  process.sleep(300)
  let at_ejection = app_requests(c.handle) + app_requests(d.handle)
  process.sleep(2500)
  assert app_requests(c.handle) + app_requests(d.handle) == at_ejection

  // ...and when the node is healthy again it is let back in.
  let assert Ok(_) = nodes.update_health(w.db, n2, nodes.Healthy)
  assert wait_until(fn() { count_state(states(w, "shop"), "ready") == 4 }, 3000)
  process.sleep(1000)
  let samples = open_loop_stop(load)

  // Clients never saw it: no GET failed, and a POST was lost only if one was
  // on the node at the instant it was marked.
  assert list.filter(samples, fn(s) { s.1 == "GET" && s.2 >= 500 || s.2 == 0 })
    == []
  assert list.count(samples, fn(s) {
      s.1 == "POST" && { s.2 >= 500 || s.2 == 0 }
    })
    <= 3
}

pub fn a_degraded_node_drains_and_takes_no_new_requests_test() {
  use w <- with_world(1000)
  let assert [n1, n2] = w.nodes
  let _ = add_instance_on(w, "shop", n1, instances.Running)
  let c = add_instance_on(w, "shop", n2, instances.Running)
  wait_for_ready(w, "shop", 2)
  let load = open_loop(w.https, [host_of(w, "shop")], 10, 100, 1000)
  process.sleep(1000)

  // An operator marks the node degraded: stop sending it new work.
  let assert Ok(_) = nodes.update_health(w.db, n2, nodes.Degraded)
  assert wait_until(
    fn() {
      list.any(states(w, "shop"), fn(t) { t.0 == c.id && t.1 == "draining" })
      || !list.any(states(w, "shop"), fn(t) { t.0 == c.id })
    },
    3000,
  )
  process.sleep(300)
  let at_drain = app_requests(c.handle)
  process.sleep(2000)
  assert app_requests(c.handle) == at_drain

  // Healthy again: it is back.
  let assert Ok(_) = nodes.update_health(w.db, n2, nodes.Healthy)
  assert wait_until(
    fn() {
      list.any(states(w, "shop"), fn(t) { t.0 == c.id && t.1 == "ready" })
    },
    3000,
  )
  let samples = open_loop_stop(load)
  assert list.filter(samples, fn(s) { s.2 >= 500 || s.2 == 0 }) == []
}

/// A node dies - the process, as far as anything can tell. The edge notices
/// from the failures themselves, at once, and clients don't; seconds later the
/// control plane's connection to it drops, the health actor records it, and
/// the database and the edge agree.
pub fn killing_a_node_is_covered_by_the_edge_at_once_and_confirmed_by_the_control_plane_test() {
  use w <- with_world(1000)
  let assert [n1, n2] = w.nodes
  let _ = add_instance_on(w, "shop", n1, instances.Running)
  let _ = add_instance_on(w, "shop", n1, instances.Running)
  let c = add_instance_on(w, "shop", n2, instances.Running)
  let d = add_instance_on(w, "shop", n2, instances.Running)
  wait_for_ready(w, "shop", 4)

  // The health actor, with the connections it would see.
  set_statuses([#(n1, Connected), #(n2, Connected)])
  let assert Ok(actor) =
    health.start(health.Deps(
      db_pool: w.pool,
      statuses: connection_states,
      interval_ms: 60_000,
    ))
  process.unlink(actor.pid)
  health.check_now(actor.data)

  let load = open_loop(w.https, [host_of(w, "shop")], 20, 200, 10)
  process.sleep(2000)
  let killed = now_ms()
  stop_app(c.handle)
  stop_app(d.handle)
  process.sleep(3000)

  // The edge covered it alone: the control plane hasn't heard yet, and
  // the database still says healthy.
  assert node_health(w, n2) == nodes.Healthy
  assert breaker_state(c.id) == "open" && breaker_state(d.id) == "open"
  let so_far = open_loop_stop_sample(load, killed)
  assert so_far.0 == []

  // Now the connection to the node drops.
  set_statuses([#(n1, Connected), #(n2, Backoff)])
  health.check_now(actor.data)
  assert node_health(w, n2) == nodes.Unreachable
  assert wait_until(
    fn() { count_state(states(w, "shop"), "unhealthy") == 2 },
    3000,
  )
  process.kill(actor.pid)
}

/// What can't be moved - an upgraded connection - is told to reconnect when its
/// node is marked unreachable, rather than being left to find out.
pub fn websockets_on_an_unreachable_node_are_told_to_reconnect_test() {
  use w <- with_world(1000)
  let assert [n1, n2] = w.nodes
  let a = add_instance_on(w, "shop", n1, instances.Running)
  let c = add_instance_on(w, "shop", n2, instances.Running)
  wait_for_ready(w, "shop", 2)

  let sockets =
    list.map(list.repeat(Nil, 8), fn(_) {
      let assert Ok(#(conn, headers)) =
        ws_open(w.https, host_of(w, "shop"), "/ws", [])
      let assert Ok(instance) = list.key_find(headers, "x-instance-id")
      #(conn, instance)
    })
  let on_n2 = list.filter(sockets, fn(s) { s.1 == c.id })
  let on_n1 = list.filter(sockets, fn(s) { s.1 == a.id })
  assert on_n2 != [] && on_n1 != []

  let assert Ok(_) = nodes.update_health(w.db, n2, nodes.Unreachable)

  // Those on the node are asked to go; the others carry on.
  list.each(on_n2, fn(s) {
    assert ws_recv(s.0, 4000) == Close(1001)
  })
  list.each(on_n1, fn(s) {
    ws_send(s.0, "still here")
    assert ws_recv(s.0, 2000) == Text(s.1 <> ":still here")
  })

  // And a reconnect lands on the healthy node.
  list.each(list.repeat(Nil, 4), fn(_) {
    let assert Ok(#(conn, headers)) =
      ws_open(w.https, host_of(w, "shop"), "/ws", [])
    assert list.key_find(headers, "x-instance-id") == Ok(a.id)
    ws_close(conn)
  })
  list.each(on_n1, fn(s) { ws_close(s.0) })
}

fn node_health(w: World, id: NodeId) -> nodes.HealthStatus {
  let assert Ok(n) = nodes.get_by_id(w.db, id)
  n.health_status
}

fn connection_states() -> List(#(NodeId, ConnectionState)) {
  ffi_statuses()
}

/// The samples up to now, without stopping the load: errors among GETs, and
/// the count.
fn open_loop_stop_sample(
  load: Load,
  _since: Int,
) -> #(List(#(Int, String, Int, String, Int)), Int) {
  let samples = open_loop_stop(load)
  #(
    list.filter(samples, fn(s) { s.1 == "GET" && { s.2 >= 500 || s.2 == 0 } }),
    list.length(samples),
  )
}

fn open_loop(
  port: Int,
  hosts: List(String),
  workers: Int,
  rps: Int,
  post_every: Int,
) -> Load {
  ffi_open_loop(port, hosts, workers, rps, post_every, "http", "/")
}

@external(erlang, "edge_flow_ffi", "open_loop")
fn ffi_open_loop(
  port: Int,
  hosts: List(String),
  workers: Int,
  rps: Int,
  post_every: Int,
  protocol: String,
  path: String,
) -> Load

@external(erlang, "edge_flow_ffi", "open_loop_stop")
fn open_loop_stop(load: Load) -> List(#(Int, String, Int, String, Int))

@external(erlang, "edge_flow_ffi", "breaker_state")
fn breaker_state(id: String) -> String

@external(erlang, "edge_flow_ffi", "app_requests")
fn app_requests(app: App) -> Int

@external(erlang, "health_test_ffi", "set_statuses")
fn set_statuses(statuses: List(#(NodeId, ConnectionState))) -> Nil

@external(erlang, "health_test_ffi", "statuses")
fn ffi_statuses() -> List(#(NodeId, ConnectionState))

// ------------------------------------------------------------------ world

pub type Ws

pub type Event {
  Text(String)
  Close(Int)
  Closed
  Timeout
}

pub type App

pub type Load

type Inst {
  Inst(id: String, db_id: ids.InstanceId, handle: App, node: NodeId)
}

type AppInfo {
  AppInfo(
    name: String,
    id: ApplicationId,
    host: String,
    placement: ids.PlacementId,
    releases: List(releases.Release),
  )
}

type World {
  World(
    db: pog.Connection,
    pool: process.Name(pog.Message),
    https: Int,
    region: ids.RegionId,
    nodes: List(NodeId),
    apps: Dict(String, AppInfo),
    resync_ms: Int,
  )
}

/// Builds the world, runs `body`, tears it down.
fn with_world(resync_ms: Int, body: fn(World) -> Nil) -> Nil {
  let pool = process.new_name("edge_flow_db")
  let assert Ok(#(conn, db_pool)) =
    db.start_stoppable(db.config_from_env(pool) |> pog.pool_size(4))
    as "could not connect to the test database - is `docker compose up -d` running? See the root README."
  delete_leftovers(conn)
  reset_ports()
  let suffix = "-" <> int.to_string(int.random(1_000_000_000))

  let assert Ok(org) =
    organizations.create(conn, "edge-flow" <> suffix, uuid.v4())
  let assert Ok(project) = projects.create(conn, org.id, "web")
  let assert Ok(region) = regions.create(conn, "edge-flow" <> suffix, "test")
  let node_ids =
    list.map([1, 2], fn(n) {
      let name = "edge-flow" <> suffix <> "-n" <> int.to_string(n)
      let assert Ok(node) =
        nodes.create(
          conn,
          region,
          name,
          name <> "@test",
          "test-mesh-public-key",
          "0.1.0",
          1000,
          2048,
          "cookie",
          51_820,
        )
      // New nodes are `unreachable` until they connect (the health actor
      // marks them healthy then); these have "connected".
      let assert Ok(_) = nodes.update_health(conn, node.id, nodes.Healthy)
      node.id
    })

  let apps =
    list.map(["shop", "blog", "api"], fn(name) {
      let assert Ok(app) =
        applications.create(
          conn,
          project.id,
          name,
          "https://example.com/" <> name,
          "",
        )
      let assert Ok(release) =
        releases.create(conn, app.id, "pending", releases.Cold, uuid.v4())
      let assert Ok(release) =
        releases.update_status(conn, release.id, releases.Built)
      let assert Ok(placement) =
        placements.upsert(conn, app.id, region.id, release.id, 1)
      let host = name <> suffix <> ".test"
      let assert Ok(_) = domains.attach(conn, host, app.id, 8080)
      store_certificate(conn, host)
      #(name, AppInfo(name, app.id, host, placement.id, [release]))
    })
    |> dict.from_list
  let world =
    World(
      db: conn,
      pool:,
      https: 0,
      region: region.id,
      nodes: node_ids,
      apps:,
      resync_ms:,
    )
  kill_gateway()
  start_gateway(world)
  let https = start_stack_edge()
  let world = World(..world, https:)

  body(world)

  stop_stack_edge()
  kill_gateway()
  delete_leftovers(conn)
  db.stop(db_pool)
}

/// The real gateway (as `edge.add_to` runs it), resolving an instance to the
/// local port its fake app listens on.
fn start_gateway(w: World) -> Nil {
  start_gateway_on(w, w.pool)
}

fn start_gateway_on(w: World, pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(started) =
    gateway.start(gateway.Deps(
      db_pool: pool,
      seal_key: Some(seal_key),
      resolve: fn(placement: routing.Placement) {
        #("127.0.0.1", lookup_port(placement.instance_id))
      },
      resync_ms: w.resync_ms,
    ))
  // Outlives this process; the next test (or `kill_gateway`) ends it.
  process.unlink(started.pid)
  Nil
}

/// A certificate for `host`, stored the way the issuer does: sealed, bound
/// to the domain. The gateway unseals it and pushes it to the edge.
fn store_certificate(conn: pog.Connection, host: String) -> Nil {
  let #(chain, key) = cert(host)
  let now = timestamp.system_time()
  let assert Ok(Nil) =
    domains.store_certificate(
      conn,
      host,
      chain,
      sealed.seal(seal_key, key, bit_array.from_string(host)),
      timestamp.add(now, duration.hours(-24)),
      timestamp.add(now, duration.hours(24 * 90)),
      timestamp.add(now, duration.hours(24 * 60)),
    )
  Nil
}

/// A new instance of `app` (a row and a fake app listening for it), taken to
/// `status`. Registered with the resolver *before* the status change that
/// makes it visible, and the bell rung again after the port is known.
fn add_instance(
  w: World,
  app: String,
  status: instances.InstanceStatus,
) -> Inst {
  let assert Ok(node) = list.first(w.nodes)
  add_instance_on(w, app, node, status)
}

/// Like `add_instance`, on a given node (the world has two).
fn add_instance_on(
  w: World,
  app: String,
  node: NodeId,
  status: instances.InstanceStatus,
) -> Inst {
  let assert Ok(info) = dict.get(w.apps, app)
  let release = latest_release(info)
  let assert Ok(row) = instances.create(w.db, info.placement, node, release.id)
  let id = ids.instance_id_to_string(row.id)
  let #(port, handle) = start_app(app, id)
  register_port(id, port)
  routing_signal.ring()
  let assert Ok(_) = case status {
    instances.Starting -> Ok(row)
    _ -> instances.update_status(w.db, row.id, status)
  }
  Inst(id, row.id, handle, node)
}

fn latest_release(info: AppInfo) -> releases.Release {
  let assert Ok(release) = list.last(info.releases)
  release
}

fn release_of(w: World, app: String, version: Int) -> releases.Release {
  let assert Ok(info) = dict.get(w.apps, app)
  let assert Ok(release) =
    list.find(info.releases, fn(r) { r.version == version })
  release
}

/// A second release of the app, built (a hot upgrade's target).
fn new_release(w: World, app: String) -> releases.Release {
  let assert Ok(info) = dict.get(w.apps, app)
  let assert Ok(release) =
    releases.create(w.db, info.id, "pending", releases.Hot, uuid.v4())
  let assert Ok(release) =
    releases.update_status(w.db, release.id, releases.Built)
  release
}

fn host_of(w: World, app: String) -> String {
  let assert Ok(info) = dict.get(w.apps, app)
  info.host
}

fn hosts(w: World) -> List(String) {
  list.map(["shop", "blog", "api"], host_of(w, _))
}

/// Host -> the ids of the instances of the app it names (read once, not per
/// sample).
fn known_instances(w: World) -> Dict(String, List(String)) {
  list.map(["shop", "blog", "api"], fn(app) {
    #(host_of(w, app), ids_of(w, app))
  })
  |> dict.from_list
}

fn dict_get(d: Dict(String, List(String)), key: String) -> List(String) {
  case dict.get(d, key) {
    Ok(v) -> v
    Error(Nil) -> []
  }
}

/// The instance ids the fake apps of `app` answer with: every instance row
/// of it (`instance_ids` reads them back from the database).
fn ids_of(w: World, app: String) -> List(String) {
  let assert Ok(info) = dict.get(w.apps, app)
  let assert Ok(rows) = instances.list_for_placement(w.db, info.placement)
  list.map(rows, fn(i) { ids.instance_id_to_string(i.id) })
}

/// What the edge's table says about `app`'s targets: `#(id, state, release)`.
fn states(w: World, app: String) -> List(#(String, String, Int)) {
  case edge_targets(host_of(w, app)) {
    Ok(targets) -> targets
    Error(Nil) -> []
  }
}

fn count_state(targets: List(#(String, String, Int)), state: String) -> Int {
  list.count(targets, fn(t) { t.1 == state })
}

fn wait_for_ready(w: World, app: String, n: Int) -> Nil {
  assert wait_until(fn() { count_state(states(w, app), "ready") == n }, 5000)
  Nil
}

fn wait_until(check: fn() -> Bool, ms: Int) -> Bool {
  sleep_until(check, ms)
}

fn delete_leftovers(conn: pog.Connection) -> Nil {
  [
    "delete from instances where node_id in
       (select id from nodes where hostname like 'edge-flow-%')",
    "delete from organizations where name like 'edge-flow-%'",
    "delete from nodes where hostname like 'edge-flow-%'",
    "delete from regions where name like 'edge-flow-%'",
  ]
  |> list.each(fn(sql) {
    let _ = pog.query(sql) |> pog.execute(conn)
    Nil
  })
}

fn metric_error(code: Int) -> Int {
  metric(#("error", code))
}

fn metric_closed(reason: String) -> Int {
  metric(#("ws_closed", atom(reason)))
}

fn soak_seconds() -> Int {
  ffi_soak_seconds()
}

// ----------------------------------------------------------- bindings

@external(erlang, "edge_flow_ffi", "cert")
fn cert(name: String) -> #(String, BitArray)

@external(erlang, "edge_flow_ffi", "start_stack_edge")
fn start_stack_edge() -> Int

@external(erlang, "edge_flow_ffi", "stop_stack_edge")
fn stop_stack_edge() -> Nil

@external(erlang, "edge_flow_ffi", "edge_targets")
fn edge_targets(host: String) -> Result(List(#(String, String, Int)), Nil)

@external(erlang, "edge_flow_ffi", "kill_gateway")
fn kill_gateway() -> Nil

@external(erlang, "edge_flow_ffi", "gateway_alive")
fn gateway_alive() -> Bool

@external(erlang, "edge_flow_ffi", "edge_hosts")
fn edge_hosts() -> Int

@external(erlang, "edge_flow_ffi", "edge_epoch")
fn edge_epoch() -> Int

@external(erlang, "edge_flow_ffi", "start_app")
fn ffi_start_app(app: String, instance: String) -> #(String, Int, App)

fn start_app(app: String, instance: String) -> #(Int, App) {
  let #(_, port, handle) = ffi_start_app(app, instance)
  #(port, handle)
}

@external(erlang, "edge_flow_ffi", "stop_app")
fn stop_app(app: App) -> Nil

@external(erlang, "edge_flow_ffi", "set_app_mode")
fn set_app_mode(app: App, mode: String) -> Nil

@external(erlang, "edge_flow_ffi", "hammer")
fn ffi_hammer(
  port: Int,
  hosts: List(String),
  workers: Int,
  protocol: String,
) -> Load

fn hammer(
  port: Int,
  hosts: List(String),
  workers: Int,
  protocol: String,
) -> Load {
  ffi_hammer(port, hosts, workers, protocol)
}

@external(erlang, "edge_flow_ffi", "hammer_stop")
fn hammer_stop(load: Load) -> List(#(Int, Int, String, String))

@external(erlang, "edge_flow_ffi", "ws_open")
fn ffi_ws_open(
  port: Int,
  sni: String,
  host: String,
  path: String,
  headers: List(#(String, String)),
) -> Result(#(Ws, List(#(String, String))), String)

fn ws_open(
  port: Int,
  host: String,
  path: String,
  headers: List(#(String, String)),
) -> Result(#(Ws, List(#(String, String))), String) {
  ffi_ws_open(port, host, host, path, headers)
}

@external(erlang, "edge_flow_ffi", "ws_send")
fn ws_send(conn: Ws, text: String) -> Nil

@external(erlang, "edge_flow_ffi", "ws_recv")
fn ws_recv(conn: Ws, timeout: Int) -> Event

@external(erlang, "edge_flow_ffi", "ws_close")
fn ws_close(conn: Ws) -> Nil

@external(erlang, "edge_flow_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "edge_flow_ffi", "metric")
fn metric(key: a) -> Int

@external(erlang, "edge_flow_ffi", "soak_seconds")
fn ffi_soak_seconds() -> Int

@external(erlang, "edge_flow_ffi", "sleep_until")
fn sleep_until(check: fn() -> Bool, ms: Int) -> Bool

@external(erlang, "edge_flow_ffi", "reset_ports")
fn reset_ports() -> Nil

@external(erlang, "edge_flow_ffi", "register_port")
fn register_port(instance: String, port: Int) -> Nil

@external(erlang, "edge_flow_ffi", "lookup_port")
fn lookup_port(instance: String) -> Int

@external(erlang, "erlang", "binary_to_atom")
fn atom(name: String) -> b
