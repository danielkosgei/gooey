//// The collector's in-memory state, per VM: the cursor to fetch from, the
//// gap and restart bookkeeping, and the last few snapshots. It is no longer
//// the record of what was collected - that is the database (`observe/store`,
//// which the collector also writes to) - so this is only what the collector
//// needs to fetch correctly and what its own `latest`/`history` answer.
//// Pure data structure - the collector actor (`observe/collector`) owns one
//// and feeds it; no I/O here.
////
//// What it does beyond remembering:
////
//// * **Cursor.** For each VM it knows the last `seq` it holds, which is what
////   to ask the node for next (`cursor`), so each snapshot is fetched once.
//// * **Gaps.** If the node's buffer overflowed before we read it, the first
////   `seq` we get is past `cursor + 1`; the missing ones are counted in
////   `lost` rather than silently skipped over. (A series we have just
////   started reading is not "lost" the samples from before we arrived.)
//// * **Restarts.** A different `boot_ms` means the node restarted and `seq`
////   begins again at 1: the cursor resets, `restarts` increments, and the
////   snapshots are kept (each carries its own `boot_ms`, so a reader can
////   tell the lives apart).
//// * **Bounds.** At most `per_vm_capacity` snapshots per VM (the oldest are
////   dropped) and at most `max_vms` VMs (a new one past that is refused, not
////   allowed to evict a VM we are already watching); `retain` forgets VMs
////   that are no longer running.

import control_plane/observe/snapshot.{type Batch, type Snapshot}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

pub opaque type Sink {
  Sink(per_vm_capacity: Int, max_vms: Int, vms: Dict(String, Series))
}

type Series {
  Series(
    boot_ms: Int,
    cursor: Int,
    /// Newest first.
    snapshots: List(Snapshot),
    received: Int,
    lost: Int,
    restarts: Int,
    /// What the node itself says: snapshots its buffer dropped and ticks it
    /// skipped, as of the last batch.
    node_dropped: Int,
    node_skipped: Int,
    last_error: Option(String),
  )
}

/// What is known about one VM's series, besides the snapshots.
pub type Info {
  Info(
    boot_ms: Int,
    cursor: Int,
    held: Int,
    received: Int,
    lost: Int,
    restarts: Int,
    node_dropped: Int,
    node_skipped: Int,
    last_error: Option(String),
  )
}

pub fn new(per_vm_capacity per_vm_capacity: Int, max_vms max_vms: Int) -> Sink {
  Sink(
    per_vm_capacity: int.max(1, per_vm_capacity),
    max_vms: int.max(1, max_vms),
    vms: dict.new(),
  )
}

/// The `seq` to ask the VM's node for snapshots after: 0 for a VM not seen.
pub fn cursor(sink: Sink, vm_id: String) -> Int {
  case dict.get(sink.vms, vm_id) {
    Ok(series) -> series.cursor
    Error(Nil) -> 0
  }
}

/// Takes in what a node returned. Snapshots at or before the cursor are
/// ignored (a repeated fetch adds nothing); a batch for a VM past `max_vms`
/// is dropped.
pub fn ingest(sink: Sink, batch: Batch) -> Sink {
  let #(sink, _added) = ingest_new(sink, batch)
  sink
}

/// As `ingest`, and also returns the snapshots this batch added to the series,
/// oldest first: the ones the store should keep. Nothing a repeated fetch
/// brings back is among them.
pub fn ingest_new(sink: Sink, batch: Batch) -> #(Sink, List(Snapshot)) {
  case dict.get(sink.vms, batch.vm_id) {
    Error(Nil) ->
      case dict.size(sink.vms) >= sink.max_vms {
        True -> #(sink, [])
        False -> {
          let #(series, added) =
            absorb(fresh_series(batch.boot_ms), batch, sink.per_vm_capacity)
          #(put(sink, batch.vm_id, series), added)
        }
      }
    Ok(series) -> {
      let series = case series.boot_ms == batch.boot_ms {
        True -> series
        False ->
          Series(
            ..series,
            boot_ms: batch.boot_ms,
            cursor: 0,
            restarts: series.restarts + 1,
          )
      }
      let #(series, added) = absorb(series, batch, sink.per_vm_capacity)
      #(put(sink, batch.vm_id, series), added)
    }
  }
}

/// A fetch for this VM failed; remembered so it can be seen, and cleared by
/// the next good batch.
pub fn record_error(sink: Sink, vm_id: String, reason: String) -> Sink {
  case dict.get(sink.vms, vm_id) {
    Ok(series) -> put(sink, vm_id, Series(..series, last_error: Some(reason)))
    // Never seen: nothing to attach it to.
    Error(Nil) -> sink
  }
}

/// Keeps only the VMs in `vm_ids` (those still running).
pub fn retain(sink: Sink, vm_ids: List(String)) -> Sink {
  Sink(
    ..sink,
    vms: dict.filter(sink.vms, fn(id, _) { list.contains(vm_ids, id) }),
  )
}

pub fn latest(sink: Sink, vm_id: String) -> Result(Snapshot, Nil) {
  case dict.get(sink.vms, vm_id) {
    Ok(series) -> list.first(series.snapshots)
    Error(Nil) -> Error(Nil)
  }
}

/// Oldest first.
pub fn history(sink: Sink, vm_id: String) -> List(Snapshot) {
  case dict.get(sink.vms, vm_id) {
    Ok(series) -> list.reverse(series.snapshots)
    Error(Nil) -> []
  }
}

pub fn info(sink: Sink, vm_id: String) -> Result(Info, Nil) {
  case dict.get(sink.vms, vm_id) {
    Ok(series) ->
      Ok(Info(
        boot_ms: series.boot_ms,
        cursor: series.cursor,
        held: list.length(series.snapshots),
        received: series.received,
        lost: series.lost,
        restarts: series.restarts,
        node_dropped: series.node_dropped,
        node_skipped: series.node_skipped,
        last_error: series.last_error,
      ))
    Error(Nil) -> Error(Nil)
  }
}

pub fn vm_ids(sink: Sink) -> List(String) {
  dict.keys(sink.vms)
}

fn fresh_series(boot_ms: Int) -> Series {
  Series(
    boot_ms:,
    cursor: 0,
    snapshots: [],
    received: 0,
    lost: 0,
    restarts: 0,
    node_dropped: 0,
    node_skipped: 0,
    last_error: None,
  )
}

fn put(sink: Sink, vm_id: String, series: Series) -> Sink {
  Sink(..sink, vms: dict.insert(sink.vms, vm_id, series))
}

/// Folds a batch's snapshots into a series whose cursor is current for the
/// batch's boot. Oldest first, so a gap is seen against the right cursor.
/// Also returns the snapshots that were added, oldest first.
fn absorb(
  series: Series,
  batch: Batch,
  capacity: Int,
) -> #(Series, List(Snapshot)) {
  let ordered =
    list.sort(batch.snapshots, fn(a, b) { int.compare(a.seq, b.seq) })
  let #(series, added) =
    list.fold(ordered, #(series, []), fn(acc, snap) {
      let #(series, added) = acc
      case snap.seq > series.cursor {
        False -> acc
        True -> {
          // A jump past cursor + 1 is a gap - unless we had no cursor yet,
          // in which case those are samples from before we started reading.
          let missed = case series.cursor {
            0 -> 0
            cursor -> snap.seq - cursor - 1
          }
          #(
            Series(
              ..series,
              cursor: snap.seq,
              lost: series.lost + missed,
              received: series.received + 1,
              snapshots: [snap, ..series.snapshots],
            ),
            [snap, ..added],
          )
        }
      }
    })
  let series =
    Series(
      ..series,
      snapshots: list.take(series.snapshots, capacity),
      node_dropped: batch.dropped,
      node_skipped: batch.skipped,
      last_error: None,
    )
  #(series, list.reverse(added))
}
