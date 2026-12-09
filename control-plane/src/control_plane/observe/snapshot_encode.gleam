//// The JSON for a `Snapshot`, the inverse of `snapshot.decode`: what is
//// stored as the body of an `observe_snapshots` row, and what the query API
//// hands back. `snapshot.decode(json.to_string(encode(s)))` is `Ok(s)` for
//// every snapshot, which the tests check.
////
//// Optional fields are written as `null` rather than left out: the decoders
//// read them with `decode.field`, which wants the key present.

import control_plane/observe/snapshot.{
  type AppTree, type Cost, type Proc, type Reductions, type Snapshot, type Top,
  type Tree, type TreeNode,
}
import gleam/json

pub fn encode(snap: Snapshot) -> json.Json {
  json.object([
    #("seq", json.int(snap.seq)),
    #("boot_ms", json.int(snap.boot_ms)),
    #("taken_at_ms", json.int(snap.taken_at_ms)),
    #("node", json.string(snap.node)),
    #("otp_release", json.string(snap.otp_release)),
    #("uptime_ms", json.int(snap.uptime_ms)),
    #("memory", json.dict(snap.memory, fn(key) { key }, json.int)),
    #("system", json.dict(snap.system, fn(key) { key }, json.int)),
    #("reductions", reductions(snap.reductions)),
    #("process_count", json.int(snap.process_count)),
    #("top", top(snap.top)),
    #("tree", json.nullable(snap.tree, tree)),
    #("tree_dropped_for_size", json.bool(snap.tree_dropped_for_size)),
    #("cost", cost(snap.cost)),
    #("interval_ms_configured", json.int(snap.interval_ms_configured)),
    #("interval_ms_effective", json.int(snap.interval_ms_effective)),
    #("dropped_total", json.int(snap.dropped_total)),
    #("skipped_ticks_total", json.int(snap.skipped_ticks_total)),
  ])
}

fn reductions(value: Reductions) -> json.Json {
  json.object([
    #("total", json.int(value.total)),
    #("delta", json.nullable(value.delta, json.int)),
    #("interval_ms", json.nullable(value.interval_ms, json.int)),
  ])
}

fn top(value: Top) -> json.Json {
  json.object([
    #("n", json.int(value.n)),
    #("memory", json.array(value.memory, proc)),
    #("reductions", json.array(value.reductions, proc)),
    #("reductions_rate", json.array(value.reductions_rate, proc)),
    #("message_queue_len", json.array(value.message_queue_len, proc)),
  ])
}

fn proc(value: Proc) -> json.Json {
  json.object([
    #("pid", json.string(value.pid)),
    #("name", json.nullable(value.name, json.string)),
    #("initial_call", json.nullable(value.initial_call, json.string)),
    #("current_function", json.nullable(value.current_function, json.string)),
    #("status", json.nullable(value.status, json.string)),
    #("memory", json.int(value.memory)),
    #("reductions", json.int(value.reductions)),
    #("reductions_delta", json.int(value.reductions_delta)),
    #("message_queue_len", json.int(value.message_queue_len)),
  ])
}

fn tree(value: Tree) -> json.Json {
  json.object([
    #("apps", json.array(value.apps, app_tree)),
    #("truncated", json.bool(value.truncated)),
  ])
}

fn app_tree(value: AppTree) -> json.Json {
  json.object([
    #("app", json.string(value.app)),
    #("vsn", json.string(value.vsn)),
    #("root", json.nullable(value.root, tree_node)),
  ])
}

fn tree_node(value: TreeNode) -> json.Json {
  json.object([
    #("id", json.string(value.id)),
    #("state", json.string(value.state)),
    #("pid", json.nullable(value.pid, json.string)),
    #("type", json.string(value.kind)),
    #("initial_call", json.nullable(value.initial_call, json.string)),
    #("modules", json.nullable(value.modules, json.string)),
    #("memory", json.nullable(value.memory, json.int)),
    #("message_queue_len", json.nullable(value.message_queue_len, json.int)),
    #("reductions", json.nullable(value.reductions, json.int)),
    #("children", json.array(value.children, tree_node)),
    #("child_count", json.nullable(value.child_count, json.int)),
    #("children_truncated", json.bool(value.children_truncated)),
    #("error", json.nullable(value.error, json.string)),
  ])
}

fn cost(value: Cost) -> json.Json {
  json.object([
    #("scan_us", json.int(value.scan_us)),
    #("reductions", json.int(value.reductions)),
  ])
}
