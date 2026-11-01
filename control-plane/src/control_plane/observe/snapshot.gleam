//// One runtime-health snapshot of a tenant's BEAM node, as the guest
//// observe agent (`priv/guest_agent/gooey_observe.erl`) produces it and
//// node-agent relays it (`GET /vms/:id/observe`). This is the schema the
//// downstream tasks - observability storage and query, the supervision tree
//// view, the mailbox/memory/reduction inspector, autoscaling metrics,
//// alerting - read; docs/node-observability.md documents each field.
////
//// Units: every `memory` is bytes; reductions are counts of work, not time.
//// `reductions.delta` and every `reductions_delta` are since the previous
//// sample on that node (`None` on the first, and on the first after the
//// sampler restarted); divide by `reductions.interval_ms` for a rate.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

pub type Snapshot {
  Snapshot(
    /// Per-boot, monotonically increasing; the reader's gap detector.
    seq: Int,
    /// Unix ms when the node started; a different value is a restarted
    /// node (and `seq` starts over).
    boot_ms: Int,
    /// Unix ms on the node when the sample was taken.
    taken_at_ms: Int,
    node: String,
    otp_release: String,
    uptime_ms: Int,
    /// `erlang:memory/0`: `total`, `processes`, `system`, `atom`, `binary`,
    /// `code`, `ets`, ...
    memory: Dict(String, Int),
    /// `process_limit`, `port_count`, `atom_count`, `ets_count`,
    /// `schedulers_online`, `run_queue`, ...
    system: Dict(String, Int),
    reductions: Reductions,
    process_count: Int,
    top: Top,
    /// `None` when the tree was left out for size (`tree_dropped_for_size`).
    tree: Option(Tree),
    tree_dropped_for_size: Bool,
    cost: Cost,
    /// How often the node was asked to sample, and how often it actually
    /// does: a slow scan stretches the interval so sampling stays within its
    /// share of a core (docs/node-observability.md, "Overhead").
    interval_ms_configured: Int,
    interval_ms_effective: Int,
    /// Snapshots the node's buffer has dropped, and ticks skipped because a
    /// scan was still running, as of this snapshot.
    dropped_total: Int,
    skipped_ticks_total: Int,
  )
}

pub type Reductions {
  Reductions(total: Int, delta: Option(Int), interval_ms: Option(Int))
}

/// The N busiest processes by each measure (`n` of them, at most).
pub type Top {
  Top(
    n: Int,
    memory: List(Proc),
    reductions: List(Proc),
    /// By `reductions_delta`: who did the most work since the last sample.
    /// Empty on the first sample.
    reductions_rate: List(Proc),
    message_queue_len: List(Proc),
  )
}

pub type Proc {
  Proc(
    pid: String,
    name: Option(String),
    initial_call: Option(String),
    current_function: Option(String),
    status: Option(String),
    memory: Int,
    reductions: Int,
    reductions_delta: Int,
    message_queue_len: Int,
  )
}

pub type Tree {
  Tree(apps: List(AppTree), truncated: Bool)
}

pub type AppTree {
  AppTree(app: String, vsn: String, root: Option(TreeNode))
}

/// A node of the supervision tree. `state` is `running`, `restarting`,
/// `undefined` or `dead`; `kind` is `supervisor`, `worker` or `unknown`.
/// A supervisor that did not answer has `error` set and no children.
pub type TreeNode {
  TreeNode(
    id: String,
    state: String,
    pid: Option(String),
    kind: String,
    initial_call: Option(String),
    modules: Option(String),
    memory: Option(Int),
    message_queue_len: Option(Int),
    reductions: Option(Int),
    children: List(TreeNode),
    child_count: Option(Int),
    children_truncated: Bool,
    error: Option(String),
  )
}

/// What taking the sample cost the node: wall time of the scan and the
/// reductions the sampler process spent.
pub type Cost {
  Cost(scan_us: Int, reductions: Int)
}

/// What a request to node-agent returned: the guest's buffer bookkeeping and
/// the snapshots.
pub type Batch {
  Batch(
    vm_id: String,
    boot_ms: Int,
    latest: Int,
    oldest: Int,
    dropped: Int,
    skipped: Int,
    snapshots: List(Snapshot),
  )
}

pub fn decode_batch(body: String) -> Result(Batch, String) {
  json.parse(body, batch_decoder())
  |> result.map_error(fn(err) { string.inspect(err) })
}

pub fn decode(body: String) -> Result(Snapshot, String) {
  json.parse(body, decoder())
  |> result.map_error(fn(err) { string.inspect(err) })
}

fn batch_decoder() -> decode.Decoder(Batch) {
  use vm_id <- decode.field("vm_id", decode.string)
  use boot_ms <- decode.field("boot_ms", decode.int)
  use latest <- decode.field("latest", decode.int)
  use oldest <- decode.field("oldest", decode.int)
  use dropped <- decode.field("dropped", decode.int)
  use skipped <- decode.field("skipped", decode.int)
  use snapshots <- decode.field("snapshots", decode.list(decoder()))
  decode.success(Batch(
    vm_id:,
    boot_ms:,
    latest:,
    oldest:,
    dropped:,
    skipped:,
    snapshots:,
  ))
}

pub fn decoder() -> decode.Decoder(Snapshot) {
  use seq <- decode.field("seq", decode.int)
  use boot_ms <- decode.field("boot_ms", decode.int)
  use taken_at_ms <- decode.field("taken_at_ms", decode.int)
  use node <- decode.field("node", decode.string)
  use otp_release <- decode.field("otp_release", decode.string)
  use uptime_ms <- decode.field("uptime_ms", decode.int)
  use memory <- decode.field("memory", decode.dict(decode.string, decode.int))
  use system <- decode.field("system", decode.dict(decode.string, decode.int))
  use reductions <- decode.field("reductions", reductions_decoder())
  use process_count <- decode.field("process_count", decode.int)
  use top <- decode.field("top", top_decoder())
  use tree <- decode.optional_field(
    "tree",
    None,
    decode.optional(tree_decoder()),
  )
  use tree_dropped_for_size <- decode.optional_field(
    "tree_dropped_for_size",
    False,
    decode.bool,
  )
  use cost <- decode.field("cost", cost_decoder())
  use interval_ms_configured <- decode.field(
    "interval_ms_configured",
    decode.int,
  )
  use interval_ms_effective <- decode.field("interval_ms_effective", decode.int)
  use dropped_total <- decode.field("dropped_total", decode.int)
  use skipped_ticks_total <- decode.field("skipped_ticks_total", decode.int)
  decode.success(Snapshot(
    seq:,
    boot_ms:,
    taken_at_ms:,
    node:,
    otp_release:,
    uptime_ms:,
    memory:,
    system:,
    reductions:,
    process_count:,
    top:,
    tree:,
    tree_dropped_for_size:,
    cost:,
    interval_ms_configured:,
    interval_ms_effective:,
    dropped_total:,
    skipped_ticks_total:,
  ))
}

fn reductions_decoder() -> decode.Decoder(Reductions) {
  use total <- decode.field("total", decode.int)
  use delta <- decode.field("delta", decode.optional(decode.int))
  use interval_ms <- decode.field("interval_ms", decode.optional(decode.int))
  decode.success(Reductions(total:, delta:, interval_ms:))
}

fn top_decoder() -> decode.Decoder(Top) {
  use n <- decode.field("n", decode.int)
  use memory <- decode.field("memory", decode.list(proc_decoder()))
  use reductions <- decode.field("reductions", decode.list(proc_decoder()))
  use reductions_rate <- decode.field(
    "reductions_rate",
    decode.list(proc_decoder()),
  )
  use message_queue_len <- decode.field(
    "message_queue_len",
    decode.list(proc_decoder()),
  )
  decode.success(Top(
    n:,
    memory:,
    reductions:,
    reductions_rate:,
    message_queue_len:,
  ))
}

fn proc_decoder() -> decode.Decoder(Proc) {
  use pid <- decode.field("pid", decode.string)
  use name <- decode.field("name", decode.optional(decode.string))
  use initial_call <- decode.field(
    "initial_call",
    decode.optional(decode.string),
  )
  use current_function <- decode.field(
    "current_function",
    decode.optional(decode.string),
  )
  use status <- decode.field("status", decode.optional(decode.string))
  use memory <- decode.field("memory", decode.int)
  use reductions <- decode.field("reductions", decode.int)
  use reductions_delta <- decode.field("reductions_delta", decode.int)
  use message_queue_len <- decode.field("message_queue_len", decode.int)
  decode.success(Proc(
    pid:,
    name:,
    initial_call:,
    current_function:,
    status:,
    memory:,
    reductions:,
    reductions_delta:,
    message_queue_len:,
  ))
}

fn tree_decoder() -> decode.Decoder(Tree) {
  use apps <- decode.field("apps", decode.list(app_tree_decoder()))
  use truncated <- decode.field("truncated", decode.bool)
  decode.success(Tree(apps:, truncated:))
}

fn app_tree_decoder() -> decode.Decoder(AppTree) {
  use app <- decode.field("app", decode.string)
  use vsn <- decode.field("vsn", decode.string)
  use root <- decode.field("root", decode.optional(tree_node_decoder()))
  decode.success(AppTree(app:, vsn:, root:))
}

fn tree_node_decoder() -> decode.Decoder(TreeNode) {
  use <- decode.recursive
  use id <- decode.field("id", decode.string)
  use state <- decode.field("state", decode.string)
  use pid <- decode.field("pid", decode.optional(decode.string))
  use kind <- decode.field("type", decode.string)
  use initial_call <- decode.optional_field(
    "initial_call",
    None,
    decode.optional(decode.string),
  )
  use modules <- decode.optional_field(
    "modules",
    None,
    decode.optional(decode.string),
  )
  use memory <- decode.optional_field(
    "memory",
    None,
    decode.optional(decode.int),
  )
  use message_queue_len <- decode.optional_field(
    "message_queue_len",
    None,
    decode.optional(decode.int),
  )
  use reductions <- decode.optional_field(
    "reductions",
    None,
    decode.optional(decode.int),
  )
  use children <- decode.optional_field(
    "children",
    [],
    decode.list(tree_node_decoder()),
  )
  use child_count <- decode.optional_field(
    "child_count",
    None,
    decode.optional(decode.int),
  )
  use children_truncated <- decode.optional_field(
    "children_truncated",
    False,
    decode.bool,
  )
  use error <- decode.optional_field(
    "error",
    None,
    decode.optional(decode.string),
  )
  decode.success(TreeNode(
    id:,
    state:,
    pid:,
    kind:,
    initial_call:,
    modules:,
    memory:,
    message_queue_len:,
    reductions:,
    children:,
    child_count:,
    children_truncated:,
    error:,
  ))
}

fn cost_decoder() -> decode.Decoder(Cost) {
  use scan_us <- decode.field("scan_us", decode.int)
  use reductions <- decode.field("reductions", decode.int)
  decode.success(Cost(scan_us:, reductions:))
}
