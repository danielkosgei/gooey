//// Tests for the per-node connection state machine.
////
//// Join/leave/flapping scenarios inject a fake `ConnectFn` instead of
//// going through real distributed Erlang - this sandbox's networking
//// can't complete a real two-node handshake (epmd registration and raw
//// TCP to the distribution port both work; the handshake itself never
//// completes, and Erlang's own `peer` module hangs the same way trying
//// to spawn a second node here). What these tests prove: the state
//// machine's transitions, backoff growth, and nodeup/nodedown filtering
//// are correct - including feeding in simulated `{nodedown, Node}`-style
//// events the same way `net_kernel:monitor_nodes` would, just sent via
//// the connector's own typed `Message` instead of a raw tuple, since
//// both paths converge on the same `handle_message` code (see the
//// actor's selector in node_connector.gleam, which handles Subject
//// messages and raw net_kernel messages identically). What they do NOT
//// prove: that a real `net_kernel:connect_node`/cookie check succeeds
//// against a real second node in any environment.
////
//// `cookie_mismatch_and_unreachable_fail_identically_test` is the
//// closest this suite gets to a real integration check, and even it
//// only exercises "can't connect at all" (a nonexistent node), not a
//// live cookie mismatch between two reachable nodes - the same
//// distributed-Erlang limitation the module doc comment calls out.
////
//// Before relying on this in production, verify real node-to-node
//// connectivity (two genuine BEAM nodes, matching/mismatched cookies) on
//// a target without this sandbox's networking quirk - a real data-plane
//// node, or plain CI/Linux.

import control_plane/clustering/dist_test_support.{ensure_test_node_alive}
import control_plane/clustering/node_connector.{
  type Status, BackoffConfig, Connected, NodeDown, NodeUp,
}
import control_plane/persistence/ids
import control_plane/persistence/nodes.{type Node as PersistedNode}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/time/timestamp
import youid/uuid

/// Fast backoff for tests - default_backoff's 1-60s range would make
/// flapping tests slow (per the task brief's own advice to keep backoff
/// timing configurable in tests).
const test_backoff = BackoffConfig(min_ms: 5, max_ms: 40)

fn fake_node(erlang_node_name: String, dist_cookie: String) -> PersistedNode {
  nodes.Node(
    id: ids.NodeId(uuid.v4()),
    region_id: ids.RegionId(uuid.v4()),
    hostname: erlang_node_name,
    erlang_node_name: erlang_node_name,
    mesh_public_key: "test-key",
    mesh_ip: "10.0.0.1",
    agent_version: "0.1.0",
    cpu_millicores: 1000,
    memory_mb: 2048,
    health_status: nodes.Unreachable,
    last_heartbeat_at: None,
    decommissioned_at: None,
    created_at: timestamp.system_time(),
    dist_cookie: dist_cookie,
    wg_listen_port: 51_820,
  )
}

fn always_succeed(_target: Atom) -> Result(Nil, String) {
  Ok(Nil)
}

fn always_fail(_target: Atom) -> Result(Nil, String) {
  Error("simulated failure")
}

/// `handle_connect` always calls `erlang:set_cookie/2` before trying the
/// injected `ConnectFn`, real or fake - and `set_cookie` itself requires
/// the *local* node to be distributed, regardless of which connect
/// function is used. So every test that starts a connector needs this
/// first, not just the one that exercises `real_connect`.
fn start_test_connector(
  node: PersistedNode,
  connect: node_connector.ConnectFn,
) {
  ensure_test_node_alive()
  let assert Ok(started) = node_connector.start(node, test_backoff, connect)
  started
}

/// Polls `get_status` until `predicate` holds or we give up, instead of a
/// fixed sleep - the connector's transitions happen on its own actor's
/// schedule (backoff timers), not ours.
fn wait_until(
  subject,
  predicate: fn(Status) -> Bool,
  tries_left: Int,
) -> Status {
  let status = node_connector.get_status(subject, 1000)
  case predicate(status), tries_left {
    True, _ -> status
    False, 0 -> status
    False, _ -> {
      process.sleep(20)
      wait_until(subject, predicate, tries_left - 1)
    }
  }
}

pub fn join_reaches_connected_test() {
  let node = fake_node("join-test@node", "cookie-a")
  let started = start_test_connector(node, always_succeed)

  let status = wait_until(started.data, fn(s) { s.state == Connected }, 50)
  assert status.state == Connected
  assert status.attempt == 0
  assert status.last_error == None
}

pub fn failed_connect_goes_to_backoff_test() {
  let node = fake_node("fail-test@node", "cookie-a")
  let started = start_test_connector(node, always_fail)

  let status = wait_until(started.data, fn(s) { s.attempt >= 1 }, 50)
  assert status.state == node_connector.Backoff
  assert status.attempt >= 1
  assert status.last_error == Some("simulated failure")
}

pub fn nodedown_after_connected_triggers_backoff_test() {
  let node = fake_node("leave-test@node", "cookie-a")
  let started = start_test_connector(node, always_succeed)
  let _ = wait_until(started.data, fn(s) { s.state == Connected }, 50)

  // Simulates a graceful leave or a healed-then-repartitioned connection:
  // what net_kernel:monitor_nodes would have delivered as a raw
  // {nodedown, Node} message, sent here as the connector's own typed
  // message instead (see the module doc comment for why that's
  // equivalent from `handle_message`'s point of view).
  process.send(started.data, NodeDown(atom.create("leave-test@node")))

  let status = wait_until(started.data, fn(s) { s.state != Connected }, 50)
  assert status.state == node_connector.Backoff
  assert status.attempt == 1
  assert status.last_error == Some("nodedown")
}

pub fn partition_then_heal_reconnects_test() {
  let node = fake_node("heal-test@node", "cookie-a")
  let started = start_test_connector(node, always_succeed)
  let _ = wait_until(started.data, fn(s) { s.state == Connected }, 50)

  process.send(started.data, NodeDown(atom.create("heal-test@node")))
  let _ =
    wait_until(started.data, fn(s) { s.state == node_connector.Backoff }, 50)

  // `always_succeed` means the backoff-scheduled retry reconnects on its
  // own, same as a healed partition would once reachability returns.
  let status = wait_until(started.data, fn(s) { s.state == Connected }, 50)
  assert status.state == Connected
  assert status.attempt == 0
}

pub fn flapping_grows_backoff_and_does_not_reconnect_instantly_test() {
  let node = fake_node("flap-test@node", "cookie-a")
  let started = start_test_connector(node, always_fail)

  // Each threshold is relative to the last observed attempt count rather
  // than an exact number, since jittered backoff (by design) can pick a
  // near-zero delay even at a high attempt count - polling can overshoot
  // a fixed target. What matters is that it keeps growing, not the exact
  // count at an arbitrary point in time.
  let after_first = wait_until(started.data, fn(s) { s.attempt >= 1 }, 50)
  let after_second =
    wait_until(started.data, fn(s) { s.attempt > after_first.attempt }, 50)
  let after_third =
    wait_until(started.data, fn(s) { s.attempt > after_second.attempt }, 50)

  assert after_first.attempt >= 1
  assert after_second.attempt > after_first.attempt
  assert after_third.attempt > after_second.attempt
  // Never spammed straight back to Connected/attempt reset while the
  // connect function keeps failing.
  assert after_third.state == node_connector.Backoff
}

pub fn nodeup_for_a_different_node_is_ignored_test() {
  let node = fake_node("target-test@node", "cookie-a")
  let started = start_test_connector(node, always_fail)
  let _ = wait_until(started.data, fn(s) { s.attempt >= 1 }, 50)

  process.send(started.data, NodeUp(atom.create("some-other-node@elsewhere")))

  // Unrelated nodeup shouldn't flip us to Connected.
  process.sleep(30)
  let status = node_connector.get_status(started.data, 1000)
  assert status.state == node_connector.Backoff
}

pub fn get_status_reports_erlang_node_name_test() {
  let node = fake_node("status-test@node", "cookie-a")
  let started = start_test_connector(node, always_succeed)

  let status = node_connector.get_status(started.data, 1000)
  assert status.erlang_node_name == "status-test@node"
}

/// Pure function, no actor/timing involved - deterministic on purpose,
/// unlike the actual runtime delay which adds jitter on top (see
/// `backoff_delay_ms` in node_connector.gleam).
pub fn backoff_cap_grows_then_caps_test() {
  assert node_connector.backoff_cap_ms(0, 1000, 60_000) == 0
  assert node_connector.backoff_cap_ms(1, 1000, 60_000) == 1000
  assert node_connector.backoff_cap_ms(2, 1000, 60_000) == 2000
  assert node_connector.backoff_cap_ms(3, 1000, 60_000) == 4000
  assert node_connector.backoff_cap_ms(4, 1000, 60_000) == 8000
  // Keeps growing...
  assert node_connector.backoff_cap_ms(6, 1000, 60_000) == 32_000
  // ...but never past max_ms, including for attempt counts high enough
  // that 2^(attempt-1) would otherwise overflow into an enormous number
  // during a long flapping period.
  assert node_connector.backoff_cap_ms(7, 1000, 60_000) == 60_000
  assert node_connector.backoff_cap_ms(1000, 1000, 60_000) == 60_000
}

/// The closest this suite gets to a real integration check (see the
/// module doc comment for what it doesn't prove): enables distribution
/// on this test-runner process itself, then uses the *real*
/// `node_connector.real_connect` - not a fake - against a node name that
/// doesn't exist. A genuine cookie mismatch against a *reachable* node
/// would fail identically (both surface as the same "failed to connect"
/// error - the exact ambiguity docs/clustering.md calls out; distributed
/// Erlang gives no way to tell them apart from the caller's side).
pub fn cookie_mismatch_and_unreachable_fail_identically_test() {
  ensure_test_node_alive()

  let assert Error(_reason) =
    node_connector.real_connect(atom.create("definitely-nonexistent@localhost"))
  Nil
}
