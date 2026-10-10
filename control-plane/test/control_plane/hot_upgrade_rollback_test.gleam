//// Automatic rollback on a failed hot upgrade, against a real node: the
//// fault-injection fixture (`test-fixtures/rollback_app`, a real OTP
//// application holding a counter in a gen_server) runs as its own OS
//// process with the real guest agent, and each broken v2 variant is
//// pushed through the production diff/package pipeline:
////
////   - `v2_code_change_crash`: the upgrade itself fails (OTP restarts the
////     node in place)
////   - `v2_crash_loop`: a new child crash-loops until its supervisor
////     gives up
////   - `v2_unhealthy`: nothing crashes, the health function fails
////   - `v2_hang`: the health function never returns
////   - `v2_halt`: the node halts shortly after the upgrade
////
//// plus `v2_ok`, which must be committed. For every broken variant the
//// node must end up back on v1: `release_handler` reporting 1.0.0 as the
//// permanent release, the health check passing, the counter's state
//// intact (except where the node itself restarted - `v2_halt`, and
//// `v2_code_change_crash`, where OTP restarts it - taking its memory),
//// and recovery within a time bound.
////
//// Needs `erlc` and real Linux OTP, like `hot_upgrade_connections_test`.

import control_plane/hot_upgrade
import control_plane/hot_upgrade_ws_fixtures as fixtures
import filepath
import gleam/bit_array
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import simplifile
import youid/uuid

const fixture_root = "test-fixtures/rollback_app"

const app = "rbapp"

/// Upgrade request to final verdict, generously bounded - the test gate
/// below soaks for 4s, and a rollback takes well under a second.
const recovery_bound_ms = 15_000

// ---------------------------------------------------------------- scenarios

pub fn a_healthy_upgrade_is_committed_test() {
  use node <- with_node("v2_ok", 4400)
  bump_to(node, 5)

  // One upgrade at a time: a second request while the first is soaking
  // is turned away.
  let pending = upgrade_async(node)
  process.sleep(1500)
  let #(busy, _) = upgrade(node)
  assert_final(busy, "FAILED busy")
  let lines = await_upgrade(pending)

  assert_final(lines, "OK 1.0.1")
  assert has_event(lines, "soaking")
  assert ctl(node, "RELEASES") |> string.contains("1.0.1:permanent")
  assert ctl(node, "VSN") == "v2/2"
  assert ctl(node, "GET") == "5"
  assert agent_status(node)
    == "STATUS current=1.0.1 permanent=1.0.1 busy=false last=1.0.1:permanent"

  // Asking again for what is already permanent does nothing.
  let #(again, _) = upgrade(node)
  assert_final(again, "OK 1.0.1")
  assert has_event(again, "already_permanent")
}

/// A committed upgrade rolled back on request - what the control plane
/// does to nodes that already committed when a later node in the same
/// rollout fails.
pub fn a_committed_upgrade_can_be_downgraded_test() {
  use node <- with_node("v2_ok", 4460)
  bump_to(node, 5)
  let #(lines, _) = upgrade(node)
  assert_final(lines, "OK 1.0.1")

  let down = agent_lines(node, "DOWNGRADE rbapp 1.0.1 1.0.0\n")
  assert_final(down, "OK 1.0.0")
  assert has_event(down, "downgrade_started")
  assert ctl(node, "RELEASES") |> string.contains("1.0.0:permanent")
  assert ctl(node, "VSN") == "v1/1"
  assert ctl(node, "GET") == "5"
  assert ctl(node, "HEALTH") == "ok"
}

/// A crash inside `code_change` happens after OTP's point of no return:
/// `release_handler` restarts the node in place, on the release that is
/// still permanent (v1). The agent reports that as a rollback. The app's
/// in-memory state doesn't survive it - OTP restarted the node.
pub fn a_crash_in_code_change_restarts_the_node_on_v1_test() {
  use node <- with_node("v2_code_change_crash", 4410)
  bump_to(node, 5)

  let #(lines, ms) = upgrade(node)
  assert_final(lines, "ROLLEDBACK")
  assert has_event(lines, "install_failed_node_restarting")
  assert !has_event(lines, "permanent")
  assert ms < recovery_bound_ms

  // Back up after the in-place restart.
  wait_for_ctl(node, 100)
  let assert Ok("1.0.0") =
    permanent_release(node.spec.root <> "/guest-root/releases/RELEASES")
  assert ctl(node, "VSN") == "v1/1"
  assert ctl(node, "HEALTH") == "ok"
  assert ctl(node, "GET") == "0"
}

pub fn a_crash_loop_is_rolled_back_test() {
  use node <- with_node("v2_crash_loop", 4420)
  bump_to(node, 5)

  let #(lines, ms) = upgrade(node)
  assert_final(lines, "ROLLEDBACK")
  assert has_event(lines, "health_failed")
  assert list.any(lines, fn(l) { string.contains(l, "crash_loop") })
  assert_back_on_v1(node, 5, ms)
}

pub fn an_unhealthy_release_is_rolled_back_test() {
  use node <- with_node("v2_unhealthy", 4430)
  bump_to(node, 5)

  let #(lines, ms) = upgrade(node)
  assert_final(lines, "ROLLEDBACK")
  assert list.any(lines, fn(l) {
    string.contains(l, "fault_injected_unhealthy")
  })
  assert_back_on_v1(node, 5, ms)
}

pub fn a_hanging_release_is_rolled_back_test() {
  use node <- with_node("v2_hang", 4440)
  bump_to(node, 5)

  let #(lines, ms) = upgrade(node)
  assert_final(lines, "ROLLEDBACK")
  assert list.any(lines, fn(l) { string.contains(l, "timeout") })
  assert_back_on_v1(node, 5, ms)
}

/// Nothing on the node can act once it has halted: recovery is restarting
/// it (what node-agent + `deploy.restart_instance` do for a VM), and that
/// must come back on v1 because v2 was never made permanent.
pub fn a_node_that_halts_comes_back_on_v1_test() {
  use node <- with_node("v2_halt", 4450)
  bump_to(node, 5)

  let #(lines, _ms) = upgrade(node)
  let assert Ok(last) = list.last(lines)
  assert string.starts_with(last, "LOST")
  assert !has_event(lines, "permanent")
  let assert Ok("1.0.0") =
    permanent_release(node.spec.root <> "/guest-root/releases/RELEASES")

  // The node restarts from its image: the v1 shipment, same release root.
  let restarted = boot(node.spec)
  assert ctl(restarted, "VSN") == "v1/1"
  assert ctl(restarted, "HEALTH") == "ok"
  assert ctl(restarted, "APP") == "running"
  // The counter lived in memory on a node that no longer exists.
  assert ctl(restarted, "GET") == "0"
  // The attempt never finished - which is what the control plane
  // reconciles from.
  assert agent_status(restarted)
    == "STATUS current=1.0.0 permanent=1.0.0 busy=false last=1.0.1:in_progress"
  stop_guest(restarted.guest)
}

// ------------------------------------------------------------------ harness

/// Everything built for one scenario, before a node is started from it.
type Spec {
  Spec(
    root: String,
    agent_port: Int,
    ctl_port: Int,
    v1_dir: String,
    v2_dir: String,
    agent_ebin: String,
  )
}

type Node {
  Node(spec: Spec, guest: Guest)
}

type Guest

type UpgradeRef

fn with_node(variant: String, base_port: Int, body: fn(Node) -> a) -> a {
  let root = "/tmp/gooey-rollback-harness-" <> uuid.v4_string()
  let v1_dir = root <> "/release-v1"
  let v2_dir = root <> "/release-" <> variant
  fixtures.build_app(
    v1_dir,
    app,
    "1.0.0",
    fixture_root,
    ["v1"],
    Some("rbapp_app"),
  )
  fixtures.build_app(
    v2_dir,
    app,
    "1.0.1",
    fixture_root,
    ["v1", variant],
    Some("rbapp_app"),
  )
  let agent_ebin = root <> "/agent-ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(agent_ebin)
  fixtures.compile_all(
    agent_ebin,
    filepath.directory_name(fixtures.agent_source),
  )
  let spec =
    Spec(
      root:,
      agent_port: base_port,
      ctl_port: base_port + 1,
      v1_dir:,
      v2_dir:,
      agent_ebin:,
    )
  let node = boot(spec)
  let out = body(node)
  stop_guest(node.guest)
  let _ = simplifile.delete(root)
  out
}

/// Starts (or restarts) the node on the v1 shipment - the same thing a
/// VM boot of the v1 image does.
fn boot(spec: Spec) -> Node {
  let guest =
    spawn_guest(
      "erl",
      [
        "-pa",
        spec.v1_dir <> "/" <> app <> "/ebin",
        "-pa",
        spec.agent_ebin,
        "-noshell",
        "-eval",
        "logger:add_handler(harness_file, logger_std_h, #{config => #{file => \""
          <> spec.root
          <> "/guest-"
          <> uuid.v4_string()
          <> ".log\"}}), {ok, _} = rbapp_ctl:start("
          <> int.to_string(spec.ctl_port)
          <> "), {ok, _} = application:ensure_all_started(rbapp), gooey_upgrade_agent:start(), timer:apply_after(300000, erlang, halt, [1])",
      ],
      spec.root,
      [
        #("GOOEY_RELEASE_ROOT", spec.root <> "/guest-root"),
        #("GOOEY_UPGRADE_AGENT_PORT", int.to_string(spec.agent_port)),
      ],
    )
  let booted = Node(spec, guest)
  wait_for_ctl(booted, 100)
  booted
}

fn wait_for_ctl(node: Node, attempts: Int) -> Nil {
  case ctl_request(node, "APP") {
    Ok("running") -> Nil
    _ if attempts > 0 -> {
      process.sleep(100)
      wait_for_ctl(node, attempts - 1)
    }
    other -> panic as { "fixture never came up: " <> string.inspect(other) }
  }
}

fn gate() -> hot_upgrade.GateConfig {
  hot_upgrade.GateConfig(
    ..hot_upgrade.default_gate_config(),
    window_ms: 4000,
    poll_ms: 100,
    grace_ms: 300,
    health_failures: 3,
    health_timeout_ms: 500,
    max_restarts: 3,
    restart_window_ms: 5000,
    health: Some(#("rbapp_health", "check")),
  )
}

fn upgrade_async(node: Node) -> UpgradeRef {
  ffi_upgrade_async(node.spec.agent_port, upgrade_request(node))
}

fn await_upgrade(ref: UpgradeRef) -> List(String) {
  let assert Ok(lines) = ffi_upgrade_await(ref, recovery_bound_ms + 5000)
  list.each(lines, fn(l) { io.println("  " <> l) })
  lines
}

/// Sends one request line to the agent and collects its reply lines.
fn agent_lines(node: Node, request: String) -> List(String) {
  await_upgrade(ffi_upgrade_async(
    node.spec.agent_port,
    bit_array.from_string(request),
  ))
}

fn agent_status(node: Node) -> String {
  let assert [line] = agent_lines(node, "STATUS\n")
  line
}

fn upgrade_request(node: Node) -> BitArray {
  let tar =
    fixtures.package_app(
      app,
      node.spec.v1_dir,
      node.spec.v2_dir,
      "1.0.1",
      gate(),
      node.spec.root <> "/work-" <> uuid.v4_string(),
    )
  let assert Ok(bytes) = simplifile.read_bits(tar)
  let header =
    "HOTUPGRADE "
    <> app
    <> " 1.0.0 1.0.1 "
    <> int.to_string(bit_array.byte_size(bytes))
    <> "\n"
  bit_array.append(bit_array.from_string(header), bytes)
}

/// Pushes v1 -> v2 and waits for the verdict; returns every reply line
/// and how long the whole upgrade (and any rollback) took.
fn upgrade(node: Node) -> #(List(String), Int) {
  let started = timestamp.system_time()
  let lines = await_upgrade(upgrade_async(node))
  let ms =
    timestamp.difference(started, timestamp.system_time())
    |> duration.to_seconds
    |> fn(s) { s *. 1000.0 }
    |> float.truncate
  #(lines, ms)
}

fn assert_back_on_v1(node: Node, count: Int, recovery_ms: Int) -> Nil {
  assert recovery_ms < recovery_bound_ms
  let releases = ctl(node, "RELEASES")
  assert string.contains(releases, "1.0.0:permanent")
  assert !string.contains(releases, "1.0.1:current")
  assert !string.contains(releases, "1.0.1:permanent")
  assert ctl(node, "VSN") == "v1/1"
  assert ctl(node, "HEALTH") == "ok"
  assert ctl(node, "APP") == "running"
  // The long-lived process kept its state through upgrade and rollback.
  assert ctl(node, "GET") == int.to_string(count)
  assert agent_status(node)
    == "STATUS current=1.0.0 permanent=1.0.0 busy=false last=1.0.1:rolled_back"
}

fn bump_to(node: Node, n: Int) -> Nil {
  int.range(from: 0, to: n, with: Nil, run: fn(_, _) {
    let _ = ctl(node, "BUMP")
    Nil
  })
}

fn ctl(node: Node, command: String) -> String {
  let assert Ok(reply) = ctl_request(node, command)
  reply
}

fn ctl_request(node: Node, command: String) -> Result(String, String) {
  tcp_request(node.spec.ctl_port, bit_array.from_string(command <> "\n"), 3000)
  |> result.try(fn(bits) {
    bit_array.to_string(bits) |> result.replace_error("not utf-8")
  })
  |> result.map(string.trim)
}

fn assert_final(lines: List(String), prefix: String) -> Nil {
  let assert Ok(last) = list.last(lines)
  assert string.starts_with(last, prefix)
}

fn has_event(lines: List(String), phase: String) -> Bool {
  list.any(lines, fn(l) { string.starts_with(l, "EVENT " <> phase <> " ") })
}

@external(erlang, "hot_upgrade_test_ffi", "spawn_guest")
fn spawn_guest(
  cmd: String,
  args: List(String),
  cwd: String,
  env: List(#(String, String)),
) -> Guest

@external(erlang, "hot_upgrade_test_ffi", "stop_guest")
fn stop_guest(guest: Guest) -> Nil

@external(erlang, "hot_upgrade_test_ffi", "tcp_request")
fn tcp_request(
  port: Int,
  request: BitArray,
  timeout_ms: Int,
) -> Result(BitArray, String)

@external(erlang, "hot_upgrade_test_ffi", "upgrade_async")
fn ffi_upgrade_async(port: Int, request: BitArray) -> UpgradeRef

@external(erlang, "hot_upgrade_test_ffi", "upgrade_await")
fn ffi_upgrade_await(
  ref: UpgradeRef,
  timeout_ms: Int,
) -> Result(List(String), String)

@external(erlang, "hot_upgrade_test_ffi", "permanent_release")
fn permanent_release(path: String) -> Result(String, String)
