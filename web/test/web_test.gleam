import gleam/option.{None, Some}
import gleam/string
import gleeunit
import web
import web/tree

pub fn main() -> Nil {
  gleeunit.main()
}

/// A frame as the control plane sends it (observe/watch), with the tree of a
/// small app: a top supervisor, a worker, and a supervisor with one worker.
fn frame(
  source: String,
  seq: Int,
  boot_ms: Int,
  worker_pid: String,
  pool_state: String,
) -> String {
  // "restarted": running again, as a new process.
  let #(pool_state, pool_pid) = case pool_state {
    "running" -> #("running", "\"<0.92.0>\"")
    "restarted" -> #("running", "\"<0.97.0>\"")
    other -> #(other, "null")
  }
  "{\"type\":\"snapshot\",\"source\":\""
  <> source
  <> "\",\"vm_id\":\"vm-1\",\"interval_ms\":1000,\"snapshot\":{\"seq\":"
  <> string.inspect(seq)
  <> ",\"boot_ms\":"
  <> string.inspect(boot_ms)
  <> ",\"taken_at_ms\":"
  <> string.inspect(boot_ms + seq * 1000)
  <> ",\"node\":\"demo@vm\",\"process_count\":61,\"tree\":{\"truncated\":false,\"apps\":["
  <> "{\"app\":\"kernel\",\"vsn\":\"10.0\",\"root\":{\"id\":\"kernel_sup\",\"state\":\"running\",\"pid\":\"<0.40.0>\",\"type\":\"supervisor\",\"children\":[],\"children_truncated\":false}},"
  <> "{\"app\":\"stdlib\",\"vsn\":\"7.0\",\"root\":null},"
  <> "{\"app\":\"demo\",\"vsn\":\"1.0.0\",\"root\":{\"id\":\"demo_sup\",\"state\":\"running\",\"pid\":\"<0.90.0>\",\"type\":\"supervisor\",\"initial_call\":\"supervisor:demo_sup/1\",\"memory\":2000,\"message_queue_len\":0,\"reductions\":100,\"child_count\":2,\"children_truncated\":false,\"error\":null,\"modules\":null,\"children\":["
  <> "{\"id\":\"worker_a\",\"state\":\"running\",\"pid\":\""
  <> worker_pid
  <> "\",\"type\":\"worker\",\"memory\":1500,\"children\":[],\"children_truncated\":false},"
  <> "{\"id\":\"pool\",\"state\":\""
  <> pool_state
  <> "\",\"pid\":"
  <> pool_pid
  <> ",\"type\":\"supervisor\",\"children\":[],\"children_truncated\":false}"
  <> "]}}]}}}"
}

fn model() -> web.Model {
  web.Model(
    fleet: web.Loading,
    vm: Some("vm-1"),
    app: None,
    generation: 1,
    socket: None,
    connection: web.Open,
    shown: None,
    history: tree.empty_history(),
    error: None,
    now_ms: 0,
  )
}

pub fn a_frame_decodes_with_its_tree_test() {
  let assert Ok(tree.SnapshotFrame(
    vm_id: "vm-1",
    source: "live",
    interval_ms: Some(1000),
    snapshot:,
  )) = tree.decode_frame(frame("live", 4, 1000, "<0.91.0>", "running"))
  assert snapshot.seq == 4
  assert snapshot.node == "demo@vm"
  let assert [_, tree.App(name: "stdlib", root: None, ..), demo] = snapshot.apps
  let assert Some(root) = demo.root
  assert root.id == "demo_sup"
  let assert [worker, _pool] = root.children
  assert worker.pid == Some("<0.91.0>")
  assert worker.memory == Some(1500)
}

pub fn an_error_frame_decodes_test() {
  assert tree.decode_frame(
      "{\"type\":\"error\",\"vm_id\":\"vm-1\",\"error\":\"gone\"}",
    )
    == Ok(tree.ErrorFrame(vm_id: "vm-1", error: "gone"))
}

pub fn the_first_app_that_is_not_otp_is_picked_test() {
  let m =
    web.received(model(), frame("live", 1, 1000, "<0.91.0>", "running"), 0)
  assert m.app == Some("demo")
}

pub fn a_child_running_as_a_new_process_is_a_restart_test() {
  let m =
    model()
    |> web.received(frame("live", 1, 1000, "<0.91.0>", "running"), 10_000)
    |> web.received(frame("live", 2, 1000, "<0.91.0>", "running"), 11_000)
  assert tree.mark_of(m.history, "demo/demo_sup/worker_a").restarts == 0

  let m = web.received(m, frame("live", 3, 1000, "<0.95.0>", "running"), 12_000)
  let mark = tree.mark_of(m.history, "demo/demo_sup/worker_a")
  assert mark.restarts == 1
  assert mark.changed_at_ms == Some(12_000)
  assert mark.pid == Some("<0.95.0>")
  // Nothing else moved.
  assert tree.mark_of(m.history, "demo/demo_sup").restarts == 0
  assert tree.total_restarts(m.history) == 1

  // Still counted later, and counted again on the next restart.
  let m = web.received(m, frame("live", 4, 1000, "<0.95.0>", "running"), 13_000)
  let m = web.received(m, frame("live", 5, 1000, "<0.99.0>", "running"), 14_000)
  assert tree.mark_of(m.history, "demo/demo_sup/worker_a").restarts == 2
}

pub fn a_child_that_goes_down_and_comes_back_is_one_restart_test() {
  let m =
    model()
    |> web.received(frame("live", 1, 1000, "<0.91.0>", "running"), 0)
    |> web.received(frame("live", 2, 1000, "<0.91.0>", "restarting"), 1000)
  let down = tree.mark_of(m.history, "demo/demo_sup/pool")
  assert down.down
  assert down.changed_at_ms == Some(1000)
  assert down.restarts == 0

  // Back, as a new process: one restart, not two.
  let m = web.received(m, frame("live", 3, 1000, "<0.91.0>", "restarted"), 2000)
  let up = tree.mark_of(m.history, "demo/demo_sup/pool")
  assert !up.down
  assert up.restarts == 1
  assert up.pid == Some("<0.97.0>")
}

pub fn a_node_that_restarted_starts_the_history_over_test() {
  let m =
    model()
    |> web.received(frame("live", 1, 1000, "<0.91.0>", "running"), 0)
    |> web.received(frame("live", 2, 1000, "<0.95.0>", "running"), 1000)
  assert tree.total_restarts(m.history) == 1
  // New boot: every pid differs, and that is not a crash of each child.
  let m = web.received(m, frame("live", 1, 9000, "<0.80.0>", "running"), 2000)
  assert tree.total_restarts(m.history) == 0
  assert m.history.boot_ms == 9000
}

pub fn a_stored_snapshot_older_than_the_shown_one_is_ignored_test() {
  let m =
    model()
    |> web.received(frame("live", 7, 1000, "<0.91.0>", "running"), 0)
    |> web.received(frame("stored", 5, 1000, "<0.80.0>", "running"), 10)
  let assert Some(shown) = m.shown
  assert shown.snapshot.seq == 7
  assert shown.source == "live"
}

pub fn an_error_frame_is_shown_until_the_next_snapshot_test() {
  let m =
    web.received(
      model(),
      "{\"type\":\"error\",\"vm_id\":\"vm-1\",\"error\":\"unreachable\"}",
      0,
    )
  assert m.error == Some("unreachable")
  let m = web.received(m, frame("live", 1, 1000, "<0.91.0>", "running"), 10)
  assert m.error == None
}

pub fn the_fleet_decodes_sorted_test() {
  assert web.decode_fleet(
      "{\"window_ms\":900000,\"vms\":[{\"vm_id\":\"vm-b\",\"boot_ms\":1,\"seq\":2,\"taken_at_ms\":3,\"metrics\":{}},{\"vm_id\":\"vm-a\",\"boot_ms\":1,\"seq\":2,\"taken_at_ms\":4,\"metrics\":{}}]}",
    )
    == Ok([web.VmRow("vm-a", 4), web.VmRow("vm-b", 3)])
}

pub fn sizes_read_as_people_write_them_test() {
  assert tree.bytes(512) == "512 B"
  assert tree.bytes(348_160) == "340 KB"
  assert tree.bytes(1_258_291) == "1.2 MB"
}
