//// The store against Postgres: what a write puts in each table, and what each
//// read gives back.

import control_plane/observe/fixtures.{snap}
import control_plane/observe/snapshot
import control_plane/observe/store.{Stat}
import control_plane/persistence/test_support.{with_db}
import gleam/list
import gleam/option.{None, Some}

@external(erlang, "observe_test_ffi", "real_batch")
fn real_batch() -> String

/// A time that is a whole number of minutes, so 60 s buckets line up with it.
const now = 1_800_000_000_000

/// A node that booted a minute ago: its seq 1, 2 and 3 were taken at
/// now - 55 s, now - 50 s and now - 45 s.
const boot = 1_799_999_940_000

pub fn a_written_snapshot_shows_in_the_fleet_and_reads_back_whole_test() {
  use db <- with_db
  let s = snap(1, boot)
  assert store.write(db, [#("vm-store-1", s)]) == Ok(Nil)
  let assert Ok(samples) = store.fleet(db, now - 300_000)
  let assert [sample] =
    list.filter(samples, fn(sample) { sample.vm_id == "vm-store-1" })
  assert sample.seq == 1
  assert list.key_find(sample.metrics, "process_count") == Ok(Some(40))
  assert list.key_find(sample.metrics, "memory_total") == Ok(Some(1_000_001))
  // The first sample of a node has no reduction delta.
  assert list.key_find(sample.metrics, "reductions_delta") == Ok(None)
  let assert Ok(Some(text)) = store.latest_body(db, "vm-store-1")
  assert snapshot.decode(text) == Ok(s)
}

pub fn writing_a_snapshot_again_stores_it_once_test() {
  use db <- with_db
  let s = snap(1, boot)
  assert store.write(db, [#("vm-store-2", s)]) == Ok(Nil)
  assert store.write(db, [#("vm-store-2", s)]) == Ok(Nil)
  let assert Ok(bodies) = store.newest(db, "vm-store-2", 10)
  assert list.length(bodies) == 1
  let assert Ok([bucket]) =
    store.series(db, "vm-store-2", now - 120_000, now, 60_000)
  assert bucket.samples == 1
}

pub fn a_series_buckets_samples_with_their_average_and_maximum_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-store-3", snap(1, boot)),
      #("vm-store-3", snap(2, boot)),
      #("vm-store-3", snap(3, boot)),
    ])
  let assert Ok([bucket]) =
    store.series(db, "vm-store-3", now - 120_000, now, 60_000)
  assert bucket.at_ms == now - 60_000
  assert bucket.samples == 3
  let assert Ok(total) = list.key_find(bucket.stats, "memory_total")
  assert total == Stat(Some(1_000_002.0), Some(1_000_003))
  let assert Ok(procs) = list.key_find(bucket.stats, "process_count")
  assert procs == Stat(Some(40.0), Some(40))
  // Null in every sample of the bucket: no average and no maximum.
  let assert Ok(deltas) = list.key_find(bucket.stats, "reductions_delta")
  assert deltas == Stat(None, None)
}

pub fn a_restarted_node_keeps_both_lives_in_its_history_test() {
  use db <- with_db
  let boot_two = boot + 10_000
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-store-4", snap(1, boot)),
      #("vm-store-4", snap(2, boot)),
      #("vm-store-4", snap(1, boot_two)),
      #("vm-store-4", snap(2, boot_two)),
    ])
  let assert Ok(newest) = store.newest(db, "vm-store-4", 10)
  assert list.map(newest, fn(body) { #(body.boot_ms, body.seq) })
    == [#(boot_two, 2), #(boot_two, 1), #(boot, 2), #(boot, 1)]
  // A cursor from the first life reads on into the second, in order.
  let assert Ok(after) = store.after(db, "vm-store-4", boot, 2, 10)
  assert list.map(after, fn(body) { #(body.boot_ms, body.seq) })
    == [#(boot_two, 1), #(boot_two, 2)]
}

pub fn prune_deletes_what_was_taken_before_the_cutoff_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-store-5", snap(1, boot)),
      #("vm-store-5", snap(2, boot)),
      #("vm-store-5", snap(3, boot)),
    ])
  // Cuts off after seq 1 (taken at now - 55 s) and before seq 2 (now - 50 s).
  assert store.prune(db, now - 52_000, now - 52_000) == Ok(Nil)
  let assert Ok(newest) = store.newest(db, "vm-store-5", 10)
  assert list.map(newest, fn(body) { body.seq }) == [3, 2]
  // A window from the cutoff on: the partial minute is read from the samples.
  let assert Ok([bucket]) =
    store.series(db, "vm-store-5", now - 52_000, now, 60_000)
  assert bucket.samples == 2
  // The minute's rollup began before the cutoff, so it went too. (The query
  // API never asks for it: its windows start at the retention horizon.)
  assert store.series_from(db, "vm-store-5", now - 60_000, now, 60_000, 60_000)
    == Ok([])
}

pub fn a_series_is_the_same_from_the_rollups_as_from_the_samples_test() {
  use db <- with_db
  let vm = "vm-store-rollups"
  // About two hours of samples, 5 s apart, from 17 s into an hour.
  let start = now - 3 * 3_600_000 + 17_000
  let seqs = from_to(1, 1500)
  let assert Ok(Nil) =
    store.write(db, list.map(seqs, fn(seq) { #(vm, snap(seq, start)) }))
  // Neither end of the window is on a minute, so both are partial periods.
  let from = start + 7777
  let to = start + 1500 * 5000 - 123_456

  let assert Ok(hours) = store.series_from(db, vm, from, to, 3_600_000, 0)
  assert list.length(hours) == 3
  assert store.series_from(db, vm, from, to, 3_600_000, 60_000) == Ok(hours)
  assert store.series_from(db, vm, from, to, 3_600_000, 600_000) == Ok(hours)
  assert store.series_from(db, vm, from, to, 3_600_000, 3_600_000) == Ok(hours)

  let assert Ok(minutes) = store.series_from(db, vm, from, to, 60_000, 0)
  assert store.series_from(db, vm, from, to, 60_000, 60_000) == Ok(minutes)
  // Picked by the step: whole minutes read the minute rollups.
  assert store.series(db, vm, from, to, 60_000) == Ok(minutes)

  // Every sample in the window is counted, once.
  let in_window =
    list.count(seqs, fn(seq) {
      let at = start + seq * 5000
      at >= from && at < to
    })
  assert list.fold(hours, 0, fn(total, bucket) { total + bucket.samples })
    == in_window
}

/// `[first, first + 1, ..., last]`.
fn from_to(first: Int, last: Int) -> List(Int) {
  case first > last {
    True -> []
    False -> [first, ..from_to(first + 1, last)]
  }
}

pub fn a_series_reads_the_rollup_period_that_divides_its_step_test() {
  assert store.rollup_period(7_200_000) == 3_600_000
  assert store.rollup_period(2_400_000) == 600_000
  assert store.rollup_period(420_000) == 60_000
  assert store.rollup_period(15_000) == 0
}

pub fn the_fleet_leaves_out_a_vm_that_has_been_quiet_test() {
  use db <- with_db
  let quiet_boot = now - 3_000_000
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-store-live", snap(1, boot)),
      #("vm-store-quiet", snap(1, quiet_boot)),
    ])
  let assert Ok(samples) = store.fleet(db, now - 300_000)
  let ids = list.map(samples, fn(sample) { sample.vm_id })
  assert list.contains(ids, "vm-store-live")
  assert !list.contains(ids, "vm-store-quiet")
}

pub fn a_vm_with_no_snapshots_has_no_latest_body_test() {
  use db <- with_db
  assert store.latest_body(db, "vm-store-never") == Ok(None)
}

pub fn a_real_snapshot_with_a_tree_reads_back_unchanged_test() {
  use db <- with_db
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  let assert Ok(last) = list.last(batch.snapshots)
  let items = list.map(batch.snapshots, fn(s) { #("vm-store-real", s) })
  assert store.write(db, items) == Ok(Nil)
  let assert Ok(Some(text)) = store.latest_body(db, "vm-store-real")
  assert snapshot.decode(text) == Ok(last)
}
