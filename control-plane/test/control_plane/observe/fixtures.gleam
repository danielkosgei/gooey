//// Hand-made snapshots and batches for the sink and collector tests: only
//// `seq` and `boot_ms` matter to them, everything else is a placeholder.

import control_plane/observe/snapshot.{type Batch, type Snapshot}
import gleam/dict
import gleam/list
import gleam/option.{None}

pub fn snap(seq: Int, boot_ms: Int) -> Snapshot {
  snapshot.Snapshot(
    seq:,
    boot_ms:,
    taken_at_ms: boot_ms + seq * 5000,
    node: "app@vm",
    otp_release: "29",
    uptime_ms: seq * 5000,
    memory: dict.from_list([#("total", 1_000_000 + seq)]),
    system: dict.new(),
    reductions: snapshot.Reductions(
      total: seq * 1000,
      delta: None,
      interval_ms: None,
    ),
    process_count: 40,
    top: snapshot.Top(
      n: 10,
      memory: [],
      reductions: [],
      reductions_rate: [],
      message_queue_len: [],
    ),
    tree: None,
    tree_dropped_for_size: False,
    cost: snapshot.Cost(scan_us: 900, reductions: 4000),
    interval_ms_configured: 5000,
    interval_ms_effective: 5000,
    dropped_total: 0,
    skipped_ticks_total: 0,
  )
}

/// What a node with `latest` snapshots, of which it still holds
/// `oldest..latest`, returns for a request after `since`, `max` at a time.
pub fn batch(
  vm_id: String,
  boot_ms: Int,
  oldest: Int,
  latest: Int,
  since: Int,
  max: Int,
) -> Batch {
  let from = case since + 1 < oldest {
    True -> oldest
    False -> since + 1
  }
  let seqs = case from > latest {
    True -> []
    False -> range(from, latest) |> list.take(max)
  }
  snapshot.Batch(
    vm_id:,
    boot_ms:,
    latest:,
    oldest:,
    dropped: oldest - 1,
    skipped: 0,
    snapshots: list.map(seqs, fn(seq) { snap(seq, boot_ms) }),
  )
}

/// `from..to` inclusive, ascending.
pub fn range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..range(from + 1, to)]
  }
}
