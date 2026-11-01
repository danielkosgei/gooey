//// The control plane's reading of a snapshot, against snapshots produced by
//// the real guest observe agent on a real BEAM node (not hand-written JSON:
//// a field renamed on either side fails here).

import control_plane/observe/snapshot
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

@external(erlang, "observe_test_ffi", "real_batch")
fn real_batch() -> String

pub fn a_real_batch_decodes_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  assert batch.vm_id == "vm-real"
  assert batch.latest == 2
  assert batch.oldest == 1
  assert batch.dropped == 0
  assert list.length(batch.snapshots) == 2

  let assert [first, second] = batch.snapshots
  assert first.seq == 1
  assert second.seq == 2
  assert first.boot_ms == batch.boot_ms
  assert second.boot_ms == batch.boot_ms
  assert second.taken_at_ms >= first.taken_at_ms
  assert first.process_count > 0
  assert first.uptime_ms > 0
  assert string.starts_with(first.node, "nonode")
    || string.contains(first.node, "@")
}

pub fn memory_and_system_numbers_are_in_the_maps_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert [first, ..] = batch.snapshots
  let assert Ok(total) = dict.get(first.memory, "total")
  let assert Ok(processes) = dict.get(first.memory, "processes")
  assert total > 0
  assert processes > 0 && processes <= total
  let assert Ok(limit) = dict.get(first.system, "process_limit")
  assert limit >= first.process_count
  let assert Ok(schedulers) = dict.get(first.system, "schedulers_online")
  assert schedulers >= 1
}

/// Rates exist from the second sample on and not before.
pub fn reduction_rates_start_with_the_second_sample_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert [first, second] = batch.snapshots
  assert first.reductions.delta == None
  assert first.reductions.interval_ms == None
  assert first.top.reductions_rate == []
  let assert Some(delta) = second.reductions.delta
  assert delta > 0
  let assert Some(interval) = second.reductions.interval_ms
  assert interval >= 0
  assert second.reductions.total >= first.reductions.total
  assert second.top.reductions_rate != []
}

pub fn the_top_lists_are_ranked_and_bounded_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert [first, ..] = batch.snapshots
  assert first.top.n == 10
  assert list.length(first.top.memory) == 10
  assert list.length(first.top.message_queue_len) == 10
  let memories = list.map(first.top.memory, fn(p) { p.memory })
  assert memories == list.reverse(list.sort(memories, int.compare))
  let queues =
    list.map(first.top.message_queue_len, fn(p) { p.message_queue_len })
  assert queues == list.reverse(list.sort(queues, int.compare))
  // Every process is identified.
  list.each(first.top.memory, fn(p) {
    assert string.starts_with(p.pid, "<")
    assert option.is_some(p.initial_call) || option.is_some(p.name)
  })
}

/// Every running application has its top supervisor, walked: `kernel`'s is
/// a supervisor with children, each child with a state and a kind.
pub fn the_supervision_tree_keeps_its_shape_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert [first, ..] = batch.snapshots
  let assert Some(tree) = first.tree
  assert !tree.truncated
  let assert Ok(kernel) = list.find(tree.apps, fn(a) { a.app == "kernel" })
  let assert Some(root) = kernel.root
  assert root.kind == "supervisor"
  assert root.state == "running"
  assert root.children != []
  assert option.is_some(root.pid)
  // Some children are not running (kernel has temporary ones on some
  // hosts): they are reported as what they are, with no pid.
  assert list.any(root.children, fn(child) { child.state == "running" })
  list.each(root.children, fn(child) {
    assert list.contains(
      ["running", "undefined", "restarting", "dead"],
      child.state,
    )
    assert option.is_some(child.pid)
      == { child.state == "running" || child.state == "dead" }
    assert child.kind == "supervisor" || child.kind == "worker"
    // A supervisor child that was walked reports its own children.
    case child.kind, child.state {
      "supervisor", "running" -> {
        assert option.is_some(child.child_count) || option.is_some(child.error)
        Nil
      }
      _, _ -> Nil
    }
  })
  assert list.length(tree.apps) >= 2
}

pub fn the_cost_of_taking_a_sample_is_in_the_snapshot_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert [first, ..] = batch.snapshots
  assert first.cost.scan_us >= 0
  assert first.cost.reductions > 0
  // The fixture agent samples only on request (interval 0).
  assert first.interval_ms_configured == 0
  assert first.interval_ms_effective >= first.interval_ms_configured
  assert first.dropped_total == 0
  assert first.skipped_ticks_total == 0
  assert !first.tree_dropped_for_size
}

pub fn a_snapshot_that_is_not_one_is_an_error_not_a_crash_test() {
  let assert Error(_) = snapshot.decode("{\"seq\": 1}")
  let assert Error(_) = snapshot.decode_batch("not json")
  let assert Error(_) = snapshot.decode_batch("{\"vm_id\":\"x\"}")
}
