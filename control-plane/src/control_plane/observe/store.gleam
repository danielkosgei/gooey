//// The durable store for runtime-health data, in the control plane's
//// Postgres (docs/observe-storage.md has the design).
////
//// Three tables, written together by `write`:
////
//// * `observe_samples` - the scalars of each snapshot (memory, process count,
////   run queue, ...). The time-series and fleet queries read only this and
////   the rollups, so they stay cheap however big a snapshot is.
//// * `observe_rollups` - those scalars summed per VM over each minute, ten
////   minutes and hour, so a series over days reads at most a few thousand
////   rows, not every sample.
//// * `observe_snapshots` - each snapshot's whole body, the supervision tree
////   and the top-N processes included, for the snapshot queries.
////
//// Retention: samples and rollups are kept `samples_retention_ms`, bodies the
//// shorter `snapshots_retention_ms`; `prune` deletes what is older.
////
//// Every write is idempotent (a snapshot already stored is left alone), so
//// the collector may write one again after a failed attempt.

import control_plane/observe/snapshot.{type Snapshot}
import control_plane/observe/snapshot_encode
import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/sql
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp
import pog

/// Seven days of samples: at the guest's default 5 s interval that is about
/// 120 thousand per VM.
pub const samples_retention_ms = 604_800_000

/// An hour of snapshot bodies.
pub const snapshots_retention_ms = 3_600_000

/// The scalars a sample keeps, by the name the query API uses for them, in
/// the order the series and fleet queries return them.
pub const metric_names = [
  "memory_total",
  "memory_processes",
  "memory_binary",
  "memory_ets",
  "process_count",
  "run_queue",
  "port_count",
  "reductions_delta",
  "max_message_queue_len",
  "scan_us",
  "interval_ms_effective",
  "dropped_total",
  "skipped_ticks_total",
]

/// The newest sample of one VM, from the fleet query.
pub type Sample {
  Sample(
    vm_id: String,
    boot_ms: Int,
    seq: Int,
    taken_at_ms: Int,
    metrics: List(#(String, Option(Int))),
  )
}

/// One bucket of a series: the samples that fell in it, and each metric's
/// average and maximum over them.
pub type Bucket {
  Bucket(at_ms: Int, samples: Int, stats: List(#(String, Stat)))
}

pub type Stat {
  Stat(avg: Option(Float), max: Option(Int))
}

/// A stored snapshot: its place in the VM's history, and its body as JSON text.
pub type Body {
  Body(boot_ms: Int, seq: Int, body: String)
}

/// The control plane's clock, in unix ms: the reference point for the time
/// windows queries and retention are measured from.
pub fn now_ms() -> Int {
  let #(seconds, nanoseconds) =
    timestamp.to_unix_seconds_and_nanoseconds(timestamp.system_time())
  seconds * 1000 + nanoseconds / 1_000_000
}

/// Stores snapshots from several VMs in one statement. Each item is the VM's
/// id and the snapshot the node sent.
pub fn write(
  db: pog.Connection,
  items: List(#(String, Snapshot)),
) -> Result(Nil, PersistenceError) {
  case items {
    [] -> Ok(Nil)
    _ ->
      case
        sql.observe_store(
          db,
          json.array(items, fn(item) { row(item.0, item.1) }),
        )
      {
        Ok(_) -> Ok(Nil)
        Error(err) -> Error(error.from_query_error(err))
      }
  }
}

/// The scalars of one snapshot, by metric name. `None` where the node did not
/// report the value (a memory type it lacks, the first sample's reduction
/// delta).
pub fn scalars(snap: Snapshot) -> List(#(String, Option(Int))) {
  let memory = fn(key) { option_of(dict.get(snap.memory, key)) }
  let system = fn(key) { option_of(dict.get(snap.system, key)) }
  [
    #("memory_total", memory("total")),
    #("memory_processes", memory("processes")),
    #("memory_binary", memory("binary")),
    #("memory_ets", memory("ets")),
    #("process_count", Some(snap.process_count)),
    #("run_queue", system("run_queue")),
    #("port_count", system("port_count")),
    #("reductions_delta", snap.reductions.delta),
    #("max_message_queue_len", max_message_queue_len(snap)),
    #("scan_us", Some(snap.cost.scan_us)),
    #("interval_ms_effective", Some(snap.interval_ms_effective)),
    #("dropped_total", Some(snap.dropped_total)),
    #("skipped_ticks_total", Some(snap.skipped_ticks_total)),
  ]
}

/// The newest samples of the VMs that have sampled since `since_ms` (unix ms),
/// one per VM.
pub fn fleet(
  db: pog.Connection,
  since_ms: Int,
) -> Result(List(Sample), PersistenceError) {
  case sql.observe_fleet_latest(db, since_ms) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Sample(
            vm_id: row.vm_id,
            boot_ms: row.boot_ms,
            seq: row.seq,
            taken_at_ms: row.taken_at_ms,
            metrics: [
              #("memory_total", row.memory_total),
              #("memory_processes", row.memory_processes),
              #("memory_binary", row.memory_binary),
              #("memory_ets", row.memory_ets),
              #("process_count", row.process_count),
              #("run_queue", row.run_queue),
              #("port_count", row.port_count),
              #("reductions_delta", row.reductions_delta),
              #("max_message_queue_len", row.max_message_queue_len),
              #("scan_us", row.scan_us),
              #("interval_ms_effective", row.interval_ms_effective),
              #("dropped_total", row.dropped_total),
              #("skipped_ticks_total", row.skipped_ticks_total),
            ],
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// One VM's samples in `[from_ms, to_ms)`, in buckets `step_ms` wide. Only the
/// buckets that have samples come back.
///
/// A step that is a whole number of hours, ten minutes or minutes is served
/// from the rollups of the longest such period (plus the samples of the
/// partial periods at either end); any other step reads the samples. The
/// answer is the same either way.
pub fn series(
  db: pog.Connection,
  vm_id: String,
  from_ms: Int,
  to_ms: Int,
  step_ms: Int,
) -> Result(List(Bucket), PersistenceError) {
  series_from(db, vm_id, from_ms, to_ms, step_ms, rollup_period(step_ms))
}

/// The rollup period a series with this step reads, or 0 for none: the
/// longest period that divides the step.
pub fn rollup_period(step_ms: Int) -> Int {
  case list.find(rollup_periods_ms, fn(period) { step_ms % period == 0 }) {
    Ok(period) -> period
    Error(Nil) -> 0
  }
}

/// The periods `observe_rollups` keeps, longest first (the values list in
/// `observe_store.sql`).
pub const rollup_periods_ms = [3_600_000, 600_000, 60_000]

/// `series`, reading whole periods of `period_ms` from the rollups (0: none,
/// every sample). The period must divide the step. Public so the tests can
/// check that every period gives the same answer.
pub fn series_from(
  db: pog.Connection,
  vm_id: String,
  from_ms: Int,
  to_ms: Int,
  step_ms: Int,
  period_ms: Int,
) -> Result(List(Bucket), PersistenceError) {
  case sql.observe_series(db, vm_id, step_ms, from_ms, to_ms, period_ms) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Bucket(at_ms: row.bucket_ms, samples: row.samples, stats: [
            #("memory_total", Stat(row.memory_total_avg, row.memory_total_max)),
            #(
              "memory_processes",
              Stat(row.memory_processes_avg, row.memory_processes_max),
            ),
            #(
              "memory_binary",
              Stat(row.memory_binary_avg, row.memory_binary_max),
            ),
            #("memory_ets", Stat(row.memory_ets_avg, row.memory_ets_max)),
            #(
              "process_count",
              Stat(row.process_count_avg, row.process_count_max),
            ),
            #("run_queue", Stat(row.run_queue_avg, row.run_queue_max)),
            #("port_count", Stat(row.port_count_avg, row.port_count_max)),
            #(
              "reductions_delta",
              Stat(row.reductions_delta_avg, row.reductions_delta_max),
            ),
            #(
              "max_message_queue_len",
              Stat(row.max_message_queue_len_avg, row.max_message_queue_len_max),
            ),
            #("scan_us", Stat(row.scan_us_avg, row.scan_us_max)),
            #(
              "interval_ms_effective",
              Stat(row.interval_ms_effective_avg, row.interval_ms_effective_max),
            ),
            #(
              "dropped_total",
              Stat(row.dropped_total_avg, row.dropped_total_max),
            ),
            #(
              "skipped_ticks_total",
              Stat(row.skipped_ticks_total_avg, row.skipped_ticks_total_max),
            ),
          ])
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// The newest snapshot body of a VM, if it has one.
pub fn latest_body(
  db: pog.Connection,
  vm_id: String,
) -> Result(Option(String), PersistenceError) {
  case sql.observe_latest_body(db, vm_id) {
    Ok(pog.Returned(_, [found])) -> Ok(Some(found.body))
    Ok(_) -> Ok(None)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// The newest `limit` snapshots of a VM, newest first.
pub fn newest(
  db: pog.Connection,
  vm_id: String,
  limit: Int,
) -> Result(List(Body), PersistenceError) {
  case sql.observe_snapshots_newest(db, vm_id, limit) {
    Ok(pog.Returned(_, rows)) ->
      Ok(list.map(rows, fn(row) { Body(row.boot_ms, row.seq, row.body) }))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Up to `limit` snapshots of a VM after the cursor `(boot_ms, seq)`, oldest
/// first. The cursor is the last one the reader has.
pub fn after(
  db: pog.Connection,
  vm_id: String,
  boot_ms: Int,
  seq: Int,
  limit: Int,
) -> Result(List(Body), PersistenceError) {
  case sql.observe_snapshots_after(db, vm_id, boot_ms, seq, limit) {
    Ok(pog.Returned(_, rows)) ->
      Ok(list.map(rows, fn(row) { Body(row.boot_ms, row.seq, row.body) }))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Deletes the samples taken before `samples_before_ms`, the rollups of
/// periods that began before it, and the snapshot bodies taken before
/// `snapshots_before_ms` (all unix ms).
///
/// A rollup that began before the cutoff is never read again: a series window
/// starts no earlier than the retention horizon, and the partial period there
/// is read from the samples.
pub fn prune(
  db: pog.Connection,
  samples_before_ms: Int,
  snapshots_before_ms: Int,
) -> Result(Nil, PersistenceError) {
  let pruned = {
    use _ <- result.try(sql.observe_prune_samples(db, samples_before_ms))
    use _ <- result.try(sql.observe_prune_rollups(db, samples_before_ms))
    sql.observe_prune_snapshots(db, snapshots_before_ms)
  }
  case pruned {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// One element of the JSON array `observe_store.sql` takes: the keys are the
/// columns it reads.
fn row(vm_id: String, snap: Snapshot) -> json.Json {
  let metrics =
    list.map(scalars(snap), fn(metric) {
      #(metric.0, json.nullable(metric.1, json.int))
    })
  json.object(
    list.flatten([
      [
        #("vm_id", json.string(vm_id)),
        #("boot_ms", json.int(snap.boot_ms)),
        #("seq", json.int(snap.seq)),
        #("taken_at_ms", json.int(snap.taken_at_ms)),
      ],
      metrics,
      [#("body", snapshot_encode.encode(snap))],
    ]),
  )
}

fn option_of(value: Result(Int, Nil)) -> Option(Int) {
  case value {
    Ok(value) -> Some(value)
    Error(Nil) -> None
  }
}

/// The largest message queue among the snapshot's top processes; `None` when
/// it has no top processes at all.
fn max_message_queue_len(snap: Snapshot) -> Option(Int) {
  case snap.top.message_queue_len {
    [] -> None
    procs ->
      Some(
        list.fold(procs, 0, fn(largest, proc) {
          case proc.message_queue_len > largest {
            True -> proc.message_queue_len
            False -> largest
          }
        }),
      )
  }
}
