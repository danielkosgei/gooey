//// The collector's polling against fake nodes: cursors, catching up,
//// gaps, restarts, errors, and not blocking on a slow node.

import control_plane/deploy/node_agent_client
import control_plane/observe/collector.{type Target, Target}
import control_plane/observe/fixtures
import control_plane/observe/snapshot.{type Batch, type Snapshot}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/list
import gleam/option.{None}

const boot = 1_700_000_000_000

/// What a fake node holds: snapshots `oldest..latest`, from this boot.
type Node {
  Node(boot: Int, oldest: Int, latest: Int, down: Bool, delay_ms: Int)
}

type Request {
  Request(vm_id: String, since: Int, max: Int, boot: Int)
}

@external(erlang, "collector_test_ffi", "put")
fn put(key: String, value: a) -> Nil

@external(erlang, "collector_test_ffi", "get")
fn get(key: String) -> Result(Dynamic, Nil)

@external(erlang, "collector_test_ffi", "reset")
fn reset() -> Nil

@external(erlang, "collector_test_ffi", "log_request")
fn log_request(request: Request) -> Nil

@external(erlang, "collector_test_ffi", "requests")
fn requests() -> List(Request)

@external(erlang, "collector_test_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "gleam_stdlib", "identity")
fn as_node(value: Dynamic) -> Node

@external(erlang, "gleam_stdlib", "identity")
fn as_ids(value: Dynamic) -> List(String)

fn set_node(vm_id: String, node: Node) -> Nil {
  put("node:" <> vm_id, node)
}

fn healthy(oldest: Int, latest: Int) -> Node {
  Node(boot:, oldest:, latest:, down: False, delay_ms: 0)
}

/// How the guest answers: a cursor from another boot is not honoured.
fn fake_fetch(
  target: Target,
  since: Int,
  max: Int,
  seen_boot: Int,
) -> Result(Batch, node_agent_client.ClientError) {
  log_request(Request(target.vm_id, since, max, seen_boot))
  let assert Ok(value) = get("node:" <> target.vm_id)
  let node = as_node(value)
  case node.delay_ms {
    0 -> Nil
    ms -> process.sleep(ms)
  }
  case node.down {
    True -> Error(node_agent_client.RequestFailed("connection refused"))
    False -> {
      let since = case seen_boot != 0 && seen_boot != node.boot {
        True -> 0
        False -> since
      }
      Ok(fixtures.batch(
        target.vm_id,
        node.boot,
        node.oldest,
        node.latest,
        since,
        max,
      ))
    }
  }
}

fn target(vm_id: String) -> Target {
  Target(vm_id, node_agent_client.client("127.0.0.1", 1))
}

fn deps(vm_ids: List(String)) -> collector.Deps {
  collector.Deps(
    targets: fn() { list.map(vm_ids, target) },
    fetch: fake_fetch,
    interval_ms: 3_600_000,
    per_vm_capacity: 50,
    max_vms: 10,
    batch_size: 5,
    max_rounds: 3,
    persist: fn(_) { Ok(Nil) },
    prune: fn() { Nil },
    prune_interval_ms: 3_600_000,
  )
}

fn with_collector(
  d: collector.Deps,
  body: fn(process.Subject(collector.Message)) -> a,
) -> a {
  reset()
  let assert Ok(started) = collector.start(d)
  let result = body(started.data)
  process.unlink(started.pid)
  process.kill(started.pid)
  result
}

fn cursor(c: process.Subject(collector.Message), vm_id: String) -> Int {
  let assert Ok(info) = collector.info(c, vm_id)
  info.cursor
}

fn seqs(c: process.Subject(collector.Message), vm_id: String) -> List(Int) {
  list.map(collector.history(c, vm_id), fn(s) { s.seq })
}

pub fn a_poll_reads_a_vm_from_the_start_and_catches_up_in_a_few_requests_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 12))
  collector.poll_now(c)
  assert seqs(c, "vm-1") == fixtures.range(1, 12)
  // Three requests of five, each from where the last ended - and the later
  // ones under the boot the node reported.
  assert requests()
    == [
      Request("vm-1", 0, 5, 0),
      Request("vm-1", 5, 5, boot),
      Request("vm-1", 10, 5, boot),
    ]
}

pub fn a_caught_up_vm_costs_one_request_and_adds_nothing_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 3))
  collector.poll_now(c)
  collector.poll_now(c)
  assert seqs(c, "vm-1") == [1, 2, 3]
  assert list.drop(requests(), 1) == [Request("vm-1", 3, 5, boot)]
  // New samples arrive: only they are fetched.
  set_node("vm-1", healthy(1, 5))
  collector.poll_now(c)
  assert seqs(c, "vm-1") == [1, 2, 3, 4, 5]
}

/// A reader far behind is not given a request storm: a poll makes at most
/// `max_rounds` requests; the rest comes on the next poll.
pub fn catching_up_is_bounded_per_poll_and_loses_nothing_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 40))
  collector.poll_now(c)
  assert cursor(c, "vm-1") == 15
  assert list.length(requests()) == 3
  collector.poll_now(c)
  collector.poll_now(c)
  assert cursor(c, "vm-1") == 40
  let assert Ok(info) = collector.info(c, "vm-1")
  assert info.lost == 0
  assert seqs(c, "vm-1") == fixtures.range(1, 40)
}

pub fn snapshots_the_node_dropped_before_we_read_are_counted_lost_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 4))
  collector.poll_now(c)
  // The node's buffer overflowed while we were away: 5-9 are gone.
  set_node("vm-1", healthy(10, 12))
  collector.poll_now(c)
  let assert Ok(info) = collector.info(c, "vm-1")
  assert info.lost == 5
  assert info.node_dropped == 9
  assert cursor(c, "vm-1") == 12
}

/// The node restarted and has already run past our old cursor: without the
/// boot time the guest would skip its first snapshots.
pub fn a_restarted_node_is_read_from_its_new_beginning_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 4))
  collector.poll_now(c)
  set_node("vm-1", Node(..healthy(1, 7), boot: boot + 120_000))
  collector.poll_now(c)
  let assert Ok(info) = collector.info(c, "vm-1")
  assert info.restarts == 1
  assert info.lost == 0
  assert info.boot_ms == boot + 120_000
  assert cursor(c, "vm-1") == 7
  let new_life =
    collector.history(c, "vm-1")
    |> list.filter(fn(s) { s.boot_ms == boot + 120_000 })
    |> list.map(fn(s) { s.seq })
  assert new_life == fixtures.range(1, 7)
}

pub fn an_unreachable_node_is_recorded_and_recovers_test() {
  use c <- with_collector(deps(["vm-1"]))
  set_node("vm-1", healthy(1, 2))
  collector.poll_now(c)
  set_node("vm-1", Node(..healthy(1, 2), down: True))
  collector.poll_now(c)
  let assert Ok(info) = collector.info(c, "vm-1")
  assert option.is_some(info.last_error)
  assert seqs(c, "vm-1") == [1, 2]
  set_node("vm-1", healthy(1, 3))
  collector.poll_now(c)
  let assert Ok(info) = collector.info(c, "vm-1")
  assert info.last_error == None
  assert seqs(c, "vm-1") == [1, 2, 3]
}

pub fn one_failing_vm_does_not_stop_the_others_test() {
  use c <- with_collector(deps(["vm-a", "vm-b"]))
  set_node("vm-a", Node(..healthy(1, 2), down: True))
  set_node("vm-b", healthy(1, 2))
  collector.poll_now(c)
  assert seqs(c, "vm-b") == [1, 2]
  assert collector.latest(c, "vm-a") == Error(Nil)
}

pub fn a_vm_that_is_no_longer_running_is_forgotten_test() {
  reset()
  put("targets", ["vm-a", "vm-b"])
  let d =
    collector.Deps(..deps([]), targets: fn() {
      let assert Ok(value) = get("targets")
      list.map(as_ids(value), target)
    })
  let assert Ok(started) = collector.start(d)
  let c = started.data
  set_node("vm-a", healthy(1, 2))
  set_node("vm-b", healthy(1, 2))
  collector.poll_now(c)
  assert list.length(collector.vm_ids(c)) == 2
  put("targets", ["vm-b"])
  collector.poll_now(c)
  assert collector.vm_ids(c) == ["vm-b"]
  process.unlink(started.pid)
  process.kill(started.pid)
}

/// On its own timer the collector polls and the data appears; and a node
/// that is slow to answer does not make the data already held unreadable.
pub fn a_slow_node_does_not_block_reading_what_is_held_test() {
  reset()
  set_node("vm-fast", healthy(1, 3))
  set_node("vm-slow", Node(..healthy(1, 3), delay_ms: 1500))
  let d = collector.Deps(..deps(["vm-fast", "vm-slow"]), interval_ms: 50)
  let assert Ok(started) = collector.start(d)
  let c = started.data

  // The fast VM's snapshots arrive by themselves.
  assert wait_until(fn() { collector.latest(c, "vm-fast") != Error(Nil) }, 3000)
  // The slow one is still being fetched; reading is not held up by it.
  let started_at = now_ms()
  let _ = collector.latest(c, "vm-fast")
  let _ = collector.vm_ids(c)
  assert now_ms() - started_at < 200
  assert collector.latest(c, "vm-slow") == Error(Nil)
  // And it arrives when it arrives.
  assert wait_until(fn() { collector.latest(c, "vm-slow") != Error(Nil) }, 5000)
  let assert Ok(latest) = collector.latest(c, "vm-fast")
  assert latest.seq == 3
  process.unlink(started.pid)
  process.kill(started.pid)
}

fn wait_until(check: fn() -> Bool, budget_ms: Int) -> Bool {
  case check() {
    True -> True
    False ->
      case budget_ms <= 0 {
        True -> False
        False -> {
          process.sleep(25)
          wait_until(check, budget_ms - 25)
        }
      }
  }
}

// The store: what a poll takes is written, and a failed write is kept.

@external(erlang, "gleam_stdlib", "identity")
fn as_items(value: Dynamic) -> List(#(String, Snapshot))

@external(erlang, "gleam_stdlib", "identity")
fn as_bool(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn as_count(value: Dynamic) -> Int

/// Everything the fake store has been given, in order.
fn persisted() -> List(#(String, Snapshot)) {
  case get("persisted") {
    Ok(value) -> as_items(value)
    Error(Nil) -> []
  }
}

fn record_persisted(items: List(#(String, Snapshot))) -> Result(Nil, String) {
  put("persisted", list.append(persisted(), items))
  Ok(Nil)
}

/// A store that refuses every write while "store_down" is set.
fn flaky_store(items: List(#(String, Snapshot))) -> Result(Nil, String) {
  case get("store_down") {
    Ok(value) ->
      case as_bool(value) {
        True -> Error("store down")
        False -> record_persisted(items)
      }
    Error(Nil) -> record_persisted(items)
  }
}

fn count_prune() -> Nil {
  let so_far = case get("pruned") {
    Ok(value) -> as_count(value)
    Error(Nil) -> 0
  }
  put("pruned", so_far + 1)
}

fn persisted_seqs(vm_id: String) -> List(Int) {
  persisted()
  |> list.filter(fn(item) { item.0 == vm_id })
  |> list.map(fn(item) { item.1.seq })
}

pub fn a_poll_writes_what_it_accepted_test() {
  use c <- with_collector(
    collector.Deps(..deps(["vm-1"]), persist: record_persisted),
  )
  set_node("vm-1", healthy(1, 3))
  collector.poll_now(c)
  assert persisted_seqs("vm-1") == [1, 2, 3]
}

pub fn a_caught_up_poll_writes_nothing_more_test() {
  use c <- with_collector(
    collector.Deps(..deps(["vm-1"]), persist: record_persisted),
  )
  set_node("vm-1", healthy(1, 3))
  collector.poll_now(c)
  collector.poll_now(c)
  // The second poll's fetch returns nothing new, so the store sees nothing
  // more: no snapshot is written twice.
  assert persisted_seqs("vm-1") == [1, 2, 3]
}

pub fn a_failed_write_is_kept_and_written_with_the_next_poll_test() {
  use c <- with_collector(
    collector.Deps(..deps(["vm-1"]), persist: flaky_store),
  )
  set_node("vm-1", healthy(1, 2))
  put("store_down", True)
  collector.poll_now(c)
  assert persisted_seqs("vm-1") == []
  // The store is back. Nothing new comes from the node, but the held ones
  // are written.
  put("store_down", False)
  collector.poll_now(c)
  assert persisted_seqs("vm-1") == [1, 2]
}

pub fn retention_runs_on_its_own_timer_test() {
  use c <- with_collector(
    collector.Deps(..deps([]), prune: count_prune, prune_interval_ms: 20),
  )
  process.sleep(120)
  // A call to the actor after the sleep makes sure the timer has fired.
  let _ = collector.vm_ids(c)
  let pruned = case get("pruned") {
    Ok(value) -> as_count(value)
    Error(Nil) -> 0
  }
  assert pruned >= 1
}
