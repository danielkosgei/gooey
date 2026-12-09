//// The supervision tree as the UI shows it: decoded from the frames the
//// control plane pushes (`/observe/vms/:vm/live`, see control-plane
//// docs/observe-storage.md), and compared with what was shown before, so a
//// crash and restart is visible even though each snapshot on its own only
//// says what is running now.
////
//// A restart is a child that, under the same supervisor and the same child
//// id, is running as a different process than before. A child that is
//// `restarting`, `undefined` (not running, e.g. a temporary child that
//// exited) or `dead` is down. The node's own restart (a new `boot_ms`) starts
//// the history over: every process is new then, and that is not N crashes.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// One message from the live socket.
pub type Frame {
  SnapshotFrame(
    vm_id: String,
    /// "live": sampled just now; "stored": the newest one in the database,
    /// sent first so the view is not empty while the first live one is taken.
    source: String,
    interval_ms: Option(Int),
    snapshot: Snapshot,
  )
  ErrorFrame(vm_id: String, error: String)
}

pub type Snapshot {
  Snapshot(
    seq: Int,
    boot_ms: Int,
    taken_at_ms: Int,
    node: String,
    process_count: Int,
    apps: List(App),
    truncated: Bool,
    tree_dropped_for_size: Bool,
  )
}

pub type App {
  App(name: String, vsn: String, root: Option(Node))
}

pub type Node {
  Node(
    id: String,
    state: String,
    pid: Option(String),
    kind: String,
    initial_call: Option(String),
    memory: Option(Int),
    message_queue_len: Option(Int),
    children: List(Node),
    children_truncated: Bool,
    error: Option(String),
  )
}

pub fn decode_frame(text: String) -> Result(Frame, String) {
  json.parse(text, frame_decoder())
  |> result.map_error(fn(_) { "a frame the UI does not understand" })
}

fn frame_decoder() -> decode.Decoder(Frame) {
  use kind <- decode.field("type", decode.string)
  use vm_id <- decode.field("vm_id", decode.string)
  case kind {
    "error" -> {
      use error <- decode.field("error", decode.string)
      decode.success(ErrorFrame(vm_id:, error:))
    }
    _ -> {
      use source <- decode.field("source", decode.string)
      use interval_ms <- decode.field(
        "interval_ms",
        decode.optional(decode.int),
      )
      use snapshot <- decode.field("snapshot", snapshot_decoder())
      decode.success(SnapshotFrame(vm_id:, source:, interval_ms:, snapshot:))
    }
  }
}

pub fn snapshot_decoder() -> decode.Decoder(Snapshot) {
  use seq <- decode.field("seq", decode.int)
  use boot_ms <- decode.field("boot_ms", decode.int)
  use taken_at_ms <- decode.field("taken_at_ms", decode.int)
  use node <- decode.optional_field("node", "", decode.string)
  use process_count <- decode.optional_field("process_count", 0, decode.int)
  use tree <- decode.optional_field(
    "tree",
    None,
    decode.optional({
      use apps <- decode.field("apps", decode.list(app_decoder()))
      use truncated <- decode.optional_field("truncated", False, decode.bool)
      decode.success(#(apps, truncated))
    }),
  )
  use tree_dropped_for_size <- decode.optional_field(
    "tree_dropped_for_size",
    False,
    decode.bool,
  )
  let #(apps, truncated) = option.unwrap(tree, #([], False))
  decode.success(Snapshot(
    seq:,
    boot_ms:,
    taken_at_ms:,
    node:,
    process_count:,
    apps:,
    truncated:,
    tree_dropped_for_size:,
  ))
}

fn app_decoder() -> decode.Decoder(App) {
  use name <- decode.field("app", decode.string)
  use vsn <- decode.optional_field("vsn", "", decode.string)
  use root <- decode.optional_field(
    "root",
    None,
    decode.optional(node_decoder()),
  )
  decode.success(App(name:, vsn:, root:))
}

fn node_decoder() -> decode.Decoder(Node) {
  use id <- decode.field("id", decode.string)
  use state <- decode.field("state", decode.string)
  use pid <- decode.optional_field("pid", None, decode.optional(decode.string))
  use kind <- decode.optional_field("type", "unknown", decode.string)
  use initial_call <- decode.optional_field(
    "initial_call",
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
  use children <- decode.optional_field(
    "children",
    [],
    decode.list(node_decoder()),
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
  decode.success(Node(
    id:,
    state:,
    pid:,
    kind:,
    initial_call:,
    memory:,
    message_queue_len:,
    children:,
    children_truncated:,
    error:,
  ))
}

// ------------------------------------------------------------- history

/// What has been seen of each child, by its path (`app/id/id/...`).
pub type History {
  History(boot_ms: Int, marks: Dict(String, Mark))
}

pub type Mark {
  Mark(
    /// The last process it ran as.
    pid: Option(String),
    /// Restarts seen since this view started watching.
    restarts: Int,
    /// When it last restarted or went down, by the browser's clock.
    changed_at_ms: Option(Int),
    /// Whether it was down when last seen.
    down: Bool,
  )
}

pub fn empty_history() -> History {
  History(boot_ms: 0, marks: dict.new())
}

/// The history after `snapshot`, seen at `now_ms`. The first snapshot (and
/// the first after the node restarted) only records what is there.
pub fn observe(history: History, snapshot: Snapshot, now_ms: Int) -> History {
  let fresh = history.boot_ms != snapshot.boot_ms
  let previous = case fresh {
    True -> dict.new()
    False -> history.marks
  }
  let marks =
    list.fold(snapshot.apps, dict.new(), fn(marks, app) {
      case app.root {
        Some(root) -> walk(root, app.name, previous, now_ms, fresh, marks)
        None -> marks
      }
    })
  History(boot_ms: snapshot.boot_ms, marks:)
}

fn walk(
  node: Node,
  parent_path: String,
  previous: Dict(String, Mark),
  now_ms: Int,
  fresh: Bool,
  marks: Dict(String, Mark),
) -> Dict(String, Mark) {
  let path = parent_path <> "/" <> node.id
  let down = is_down(node)
  let mark = case dict.get(previous, path) {
    Error(Nil) ->
      Mark(
        pid: node.pid,
        restarts: 0,
        changed_at_ms: case down && !fresh {
          True -> Some(now_ms)
          False -> None
        },
        down:,
      )
    Ok(before) -> {
      let restarted = case before.pid, node.pid {
        Some(old), Some(new) -> old != new
        _, _ -> False
      }
      let went_down = down && !before.down
      Mark(
        pid: option.or(node.pid, before.pid),
        restarts: case restarted {
          True -> before.restarts + 1
          False -> before.restarts
        },
        changed_at_ms: case restarted || went_down {
          True -> Some(now_ms)
          False -> before.changed_at_ms
        },
        down:,
      )
    }
  }
  let marks = dict.insert(marks, path, mark)
  list.fold(node.children, marks, fn(marks, child) {
    walk(child, path, previous, now_ms, fresh, marks)
  })
}

pub fn is_down(node: Node) -> Bool {
  node.state != "running"
}

pub fn mark_of(history: History, path: String) -> Mark {
  case dict.get(history.marks, path) {
    Ok(mark) -> mark
    Error(Nil) -> Mark(pid: None, restarts: 0, changed_at_ms: None, down: False)
  }
}

/// Every restart counted in `history`, over every child.
pub fn total_restarts(history: History) -> Int {
  dict.fold(history.marks, 0, fn(sum, _, mark) { sum + mark.restarts })
}

/// "1.2 MB", "340 KB", "512 B".
pub fn bytes(n: Int) -> String {
  case n {
    _ if n >= 1_048_576 -> tenths({ n * 10 + 524_288 } / 1_048_576) <> " MB"
    _ if n >= 1024 -> int.to_string(n / 1024) <> " KB"
    _ -> int.to_string(n) <> " B"
  }
}

fn tenths(n: Int) -> String {
  int.to_string(n / 10) <> "." <> int.to_string(n % 10)
}
