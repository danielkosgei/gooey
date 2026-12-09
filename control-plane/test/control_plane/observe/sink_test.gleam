import control_plane/observe/fixtures.{batch, snap}
import control_plane/observe/sink
import control_plane/observe/snapshot
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const boot = 1_700_000_000_000

fn new() -> sink.Sink {
  sink.new(per_vm_capacity: 5, max_vms: 3)
}

fn seqs(s: sink.Sink, vm: String) -> List(Int) {
  list.map(sink.history(s, vm), fn(x) { x.seq })
}

pub fn an_unseen_vm_has_nothing_and_a_zero_cursor_test() {
  let s = new()
  assert sink.cursor(s, "vm-1") == 0
  assert sink.latest(s, "vm-1") == Error(Nil)
  assert sink.history(s, "vm-1") == []
  assert sink.info(s, "vm-1") == Error(Nil)
}

pub fn a_batch_advances_the_cursor_and_keeps_oldest_first_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 3, 0, 5))
  assert sink.cursor(s, "vm-1") == 3
  assert seqs(s, "vm-1") == [1, 2, 3]
  let assert Ok(latest) = sink.latest(s, "vm-1")
  assert latest.seq == 3
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.received == 3
  assert info.lost == 0
  assert info.restarts == 0
  assert info.boot_ms == boot
}

pub fn reading_the_same_snapshots_twice_adds_nothing_test() {
  let b = batch("vm-1", boot, 1, 3, 0, 5)
  let s = sink.ingest(sink.ingest(new(), b), b)
  assert seqs(s, "vm-1") == [1, 2, 3]
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.received == 3
}

/// The node's buffer overflowed before we read: 4 and 5 are gone, and that
/// is said, not skipped over.
pub fn a_gap_is_counted_as_lost_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 3, 0, 5))
  let s = sink.ingest(s, batch("vm-1", boot, 6, 9, 3, 5))
  // Capacity 5: the two oldest of the seven are dropped.
  assert seqs(s, "vm-1") == [3, 6, 7, 8, 9]
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.lost == 2
  assert info.cursor == 9
  // What the node itself reports.
  assert info.node_dropped == 5
}

/// A series first read late is not "lost" the samples from before we came.
pub fn joining_late_is_not_a_loss_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 40, 44, 0, 5))
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.lost == 0
  assert seqs(s, "vm-1") == [40, 41, 42, 43, 44]
}

/// Different boot time: the node restarted and its seq began again. The
/// cursor resets, the restart is counted, nothing is lost or merged away.
pub fn a_restart_resets_the_cursor_and_keeps_both_lives_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 3, 0, 5))
  let s = sink.ingest(s, batch("vm-1", boot + 60_000, 1, 2, 0, 5))
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.restarts == 1
  assert info.lost == 0
  assert info.cursor == 2
  assert info.boot_ms == boot + 60_000
  let lives = list.map(sink.history(s, "vm-1"), fn(x) { #(x.boot_ms, x.seq) })
  assert lives
    == [
      #(boot, 1),
      #(boot, 2),
      #(boot, 3),
      #(boot + 60_000, 1),
      #(boot + 60_000, 2),
    ]
}

pub fn the_oldest_are_dropped_past_the_capacity_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 4, 0, 10))
  let s = sink.ingest(s, batch("vm-1", boot, 1, 9, 4, 10))
  assert seqs(s, "vm-1") == [5, 6, 7, 8, 9]
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.held == 5
  assert info.received == 9
}

pub fn vms_are_bounded_and_a_new_one_cannot_evict_a_watched_one_test() {
  let s =
    list.fold(["a", "b", "c", "d"], new(), fn(s, vm) {
      sink.ingest(s, batch(vm, boot, 1, 1, 0, 5))
    })
  assert list.sort(sink.vm_ids(s), fn(x, y) { string.compare(x, y) })
    == ["a", "b", "c"]
  assert sink.latest(s, "d") == Error(Nil)
}

pub fn retain_forgets_vms_that_are_no_longer_running_test() {
  let s =
    list.fold(["a", "b"], new(), fn(s, vm) {
      sink.ingest(s, batch(vm, boot, 1, 2, 0, 5))
    })
  let s = sink.retain(s, ["b"])
  assert sink.vm_ids(s) == ["b"]
  assert sink.cursor(s, "a") == 0
}

pub fn a_failed_fetch_is_remembered_until_the_next_good_one_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 2, 0, 5))
  let s = sink.record_error(s, "vm-1", "node-agent unreachable")
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.last_error == Some("node-agent unreachable")
  // The data already held is untouched.
  assert seqs(s, "vm-1") == [1, 2]
  let s = sink.ingest(s, batch("vm-1", boot, 1, 3, 2, 5))
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.last_error == None
  // An error for a VM never seen has nothing to attach to.
  let s = sink.record_error(new(), "ghost", "x")
  assert sink.vm_ids(s) == []
}

pub fn snapshots_within_a_batch_may_arrive_in_any_order_test() {
  let b =
    snapshot.Batch(..batch("vm-1", boot, 1, 3, 0, 5), snapshots: [
      snap(3, boot),
      snap(1, boot),
      snap(2, boot),
    ])
  let s = sink.ingest(new(), b)
  assert seqs(s, "vm-1") == [1, 2, 3]
  let assert Ok(info) = sink.info(s, "vm-1")
  assert info.lost == 0
}

pub fn ingest_new_reports_what_the_batch_added_and_nothing_it_repeats_test() {
  let #(s, added) = sink.ingest_new(new(), batch("vm-1", boot, 1, 3, 0, 5))
  assert list.map(added, fn(x) { x.seq }) == [1, 2, 3]
  // The same batch again adds nothing to the series, so nothing to store.
  let #(_, again) = sink.ingest_new(s, batch("vm-1", boot, 1, 3, 0, 5))
  assert again == []
}

pub fn ingest_new_reports_a_restarted_nodes_snapshots_as_added_test() {
  let s = sink.ingest(new(), batch("vm-1", boot, 1, 3, 0, 5))
  // A new boot begins its seq again at 1: those are new, whatever the seq.
  let boot2 = boot + 3_600_000
  let #(_, added) = sink.ingest_new(s, batch("vm-1", boot2, 1, 2, 0, 5))
  assert list.map(added, fn(x) { #(x.boot_ms, x.seq) })
    == [#(boot2, 1), #(boot2, 2)]
}
