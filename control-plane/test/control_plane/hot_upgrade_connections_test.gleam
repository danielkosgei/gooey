//// The connection-draining harness: a real WebSocket server (the
//// fixture app under `test-fixtures/ws_app`, one supervised gen_server
//// per connection holding a message counter) running as its own OS
//// process with the real guest upgrade agent, and N real WebSocket
//// clients (`hot_upgrade_ws_client.erl`) holding connections open and
//// verifying, on every reply, that the server-side counter continues
//// exactly where it left off - through real hot upgrades driven by the
//// same `hotupgrade.diff_releases` + `hot_upgrade.package_upgrade`
//// pipeline production uses.
////
//// Scenarios (each its own test, each a fresh guest node):
////
////   1. an upgrade that adds a function (no state change)
////   2. an upgrade that changes the state shape (state migrated)
////   3. a broken upgrade (handler starts crashing after the install):
////      the health gate rolls back, state shape and all
////   4. an upgrade that loads fine but whose app health check fails:
////      rolled back with zero disconnects
////   5. a connection stuck in a long call when the upgrade starts: the
////      upgrade is refused before anything changes
////   6. two upgrades back to back
////
//// The harness fails on any *unexpected* disconnect or sequence gap.
//// `GOOEY_HARNESS_CONNECTIONS` overrides the default of 500 connections.
////
//// Runs a genuinely separate `erl` OS process per scenario, and needs
//// real Linux OTP semantics for `release_handler:make_permanent/1` -
//// on native Windows that call has a `{win32, nt}`-only service branch
//// (see docs/hot-upgrade-deploy.md); the agent tolerates it and
//// reports success, but run this from WSL/Linux (as CI does) for the
//// faithful result.

import control_plane/build/shell
import control_plane/hot_upgrade
import control_plane/hotupgrade
import envoy
import filepath
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import simplifile
import youid/uuid

const fixtures = "test-fixtures/ws_app"

const agent_source = "priv/guest_agent/gooey_upgrade_agent.erl"

const app = "wsapp"

// ---------------------------------------------------------------- scenarios

pub fn upgrade_that_adds_a_function_drops_no_connections_test() {
  use env <- with_env(["v1"], [["v1", "v2_add_function"]], 4300)
  let assert [_, v2] = env.releases
  let clients = start_clients(env, 50)
  process.sleep(800)

  let lines = upgrade(env, "1.0.0", v2, "1.0.1")
  assert_final(lines, "OK ")

  process.sleep(1000)
  let stats = stats_of(clients)
  assert stat(stats, "disconnects") == 0
  assert stat(stats, "gaps") == 0
  assert stat(stats, "connected") == env.connections
  assert stat(stats, "messages") > env.connections
  // Both versions really served traffic on the same connections.
  assert ws_tags(clients) == ["v1", "v2"]
  // The new function is live on the migrated processes.
  let infos = ws_command(clients, "info")
  assert list.all(infos, fn(i) { string.contains(i, "describe=added-function") })
  let _ = ws_stop(clients)
  Nil
}

pub fn upgrade_that_changes_state_shape_migrates_every_connection_test() {
  use env <- with_env(["v1"], [["v1", "v3_state_change"]], 4310)
  let assert [_, v3] = env.releases
  let clients = start_clients(env, 50)
  process.sleep(800)

  let lines = upgrade(env, "1.0.0", v3, "1.0.1")
  assert_final(lines, "OK ")
  process.sleep(800)

  let stats = stats_of(clients)
  io.println(
    "stats after upgrade: "
    <> string.inspect(stats)
    <> " tags="
    <> string.inspect(ws_tags(clients)),
  )
  assert stat(stats, "disconnects") == 0
  assert stat(stats, "gaps") == 0
  // Every connection's state was migrated: the new field is present with
  // its default value, the state version tag moved, and the counter kept
  // counting (gaps == 0 above).
  let infos = ws_command(clients, "info")
  assert list.all(infos, fn(i) {
    string.contains(i, "state_vsn=2") && string.contains(i, "label=default")
  })
  let _ = ws_stop(clients)
  Nil
}

pub fn a_broken_upgrade_is_rolled_back_including_the_state_shape_test() {
  use env <- with_env(
    ["v1"],
    [["v1", "v3_state_change"], ["v1", "v3_state_change", "v4_broken"]],
    4320,
  )
  let assert [_, v3, v4] = env.releases
  let clients = start_clients(env, 60)
  process.sleep(500)

  assert_final(upgrade(env, "1.0.0", v3, "1.0.1"), "OK ")
  process.sleep(500)

  // v4 installs cleanly (state migrated 2 -> 3) and only misbehaves once
  // traffic hits its bug. Send the poison message from a handful of
  // clients as soon as v4 is serving, i.e. inside the health window.
  let pending = upgrade_async(env, "1.0.1", v4, "1.0.2")
  wait_for_tag(clients, "v4", 15_000)
  let _ = ws_command_subset(clients, 0, 5, "poison")
  let lines = await_upgrade(pending)

  assert_final(lines, "ROLLEDBACK ")
  assert has_event(lines, "health_failed")
  assert has_event(lines, "rollback_started")
  assert has_event(lines, "rolled_back")
  assert !has_event(lines, "permanent")
  // The previous release was still the permanent one when the rollback began.
  assert list.any(lines, fn(l) {
    string.contains(l, "rollback_started") && string.contains(l, "permanent")
  })

  process.sleep(800)
  let stats = stats_of(clients)
  // Only the connections that sent the poison message were lost - the
  // bound - and nothing else: no gaps anywhere.
  assert stat(stats, "disconnects") == 5
  assert stat(stats, "gaps") == 0
  // Survivors were migrated *back*: state v2 (no `seen`), served by v3 code.
  let survivors_info =
    ws_command_subset(clients, 5, env.connections - 5, "info")
  assert list.all(survivors_info, fn(i) {
    string.contains(i, "state_vsn=2") && !string.contains(i, "seen=")
  })
  let replies = ws_command_subset(clients, 5, env.connections - 5, "msg")
  assert list.all(replies, fn(r) { string.ends_with(r, "|v3") })
  let _ = ws_stop(clients)
  Nil
}

pub fn an_unhealthy_upgrade_is_rolled_back_with_zero_disconnects_test() {
  use env <- with_env(
    ["v1"],
    [["v1", "v2_add_function"], ["v1", "v2_add_function", "v5_unhealthy"]],
    4330,
  )
  let assert [_, v2, v5] = env.releases
  let clients = start_clients(env, 50)
  process.sleep(500)
  assert_final(upgrade(env, "1.0.0", v2, "1.0.1"), "OK ")

  // Loads and migrates fine, crashes nothing - but the app's own health
  // function reports failure, so the gate must still refuse to make it
  // permanent.
  let lines = upgrade(env, "1.0.1", v5, "1.0.2")
  assert_final(lines, "ROLLEDBACK ")
  assert has_event(lines, "health_failed")
  assert !has_event(lines, "permanent")

  process.sleep(500)
  let stats = stats_of(clients)
  assert stat(stats, "disconnects") == 0
  assert stat(stats, "gaps") == 0
  let _ = ws_stop(clients)
  Nil
}

pub fn a_stuck_connection_makes_the_upgrade_abort_before_changing_anything_test() {
  use env <- with_env(["v1"], [["v1", "v2_add_function"]], 4340)
  let assert [_, v2] = env.releases
  let clients = start_clients(env, 40)
  process.sleep(500)

  // Three connections are stuck in a long handler call. `release_handler`
  // would silently skip suspending them (they would then never get their
  // code_change and crash on their first post-upgrade message), so the
  // pre-flight probe must refuse the upgrade up front.
  ws_cast_subset(clients, 0, 3, "sleep:5000")
  process.sleep(400)
  let lines = upgrade(env, "1.0.0", v2, "1.0.1")
  assert_final(lines, "FAILED ")
  assert has_event(lines, "preflight_aborted")
  assert list.any(lines, fn(l) {
    string.contains(l, "unresponsive_connections")
  })
  assert !has_event(lines, "installed")

  // Let the stuck handlers finish; nothing disconnected, nothing skipped,
  // and the node is still entirely on v1.
  process.sleep(5500)
  let stats = stats_of(clients)
  assert stat(stats, "disconnects") == 0
  assert stat(stats, "gaps") == 0
  assert ws_tags(clients) == ["v1"]
  let _ = ws_stop(clients)
  Nil
}

pub fn two_upgrades_back_to_back_drop_nothing_test() {
  use env <- with_env(
    ["v1"],
    [["v1", "v2_add_function"], ["v1", "v3_state_change"]],
    4350,
  )
  let assert [_, v2, v3] = env.releases
  let clients = start_clients(env, 50)
  process.sleep(500)

  assert_final(upgrade(env, "1.0.0", v2, "1.0.1"), "OK ")
  // No settling time between the two: the second install must find the
  // first's old code already dealt with (soft purge - never a hard purge
  // of processes still on it).
  assert_final(upgrade(env, "1.0.1", v3, "1.0.2"), "OK ")

  process.sleep(800)
  let stats = stats_of(clients)
  assert stat(stats, "disconnects") == 0
  assert stat(stats, "gaps") == 0
  assert ws_tags(clients) == ["v1", "v2", "v3"]
  let infos = ws_command(clients, "info")
  assert list.all(infos, fn(i) { string.contains(i, "state_vsn=2") })
  let _ = ws_stop(clients)
  Nil
}

// ------------------------------------------------------------------ harness

type Env {
  Env(
    root: String,
    agent_port: Int,
    ws_port: Int,
    connections: Int,
    /// Shipment dirs for the baseline and each upgrade target, in order.
    releases: List(String),
  )
}

type Guest

type Clients

/// Builds every release (`baseline` first - its override list names the
/// fixture directories layered over `common/`), boots the baseline as a
/// separate `erl` node running the real guest agent, runs `body`, and
/// always tears the node down.
fn with_env(
  baseline: List(String),
  targets: List(List(String)),
  base_port: Int,
  body: fn(Env) -> a,
) -> a {
  let root = "/tmp/gooey-conn-harness-" <> uuid.v4_string()
  let connections =
    envoy.get("GOOEY_HARNESS_CONNECTIONS")
    |> result.try(int.parse)
    |> result.unwrap(500)
  let all = [baseline, ..targets]
  let releases =
    list.index_map(all, fn(overrides, i) {
      let dir = root <> "/release-" <> int.to_string(i)
      build_release(dir, "1.0." <> int.to_string(i), overrides)
      dir
    })
  let assert [baseline_dir, ..] = releases
  let agent_ebin = root <> "/agent-ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(agent_ebin)
  compile_all(agent_ebin, filepath.directory_name(agent_source))

  let env =
    Env(
      root:,
      agent_port: base_port,
      ws_port: base_port + 1,
      connections:,
      releases:,
    )
  let guest =
    spawn_guest(
      "erl",
      [
        "-pa",
        baseline_dir <> "/" <> app <> "/ebin",
        "-pa",
        agent_ebin,
        "-noshell",
        "-eval",
        "logger:add_handler(harness_file, logger_std_h, #{config => #{file => \""
          <> root
          <> "/guest.log\"}}), ws_boot:start("
          <> int.to_string(env.ws_port)
          <> "), gooey_upgrade_agent:start(), timer:apply_after(300000, erlang, halt, [1])",
      ],
      root,
      [
        #("GOOEY_RELEASE_ROOT", root <> "/guest-root"),
        #("GOOEY_UPGRADE_AGENT_PORT", int.to_string(env.agent_port)),
      ],
    )
  wait_for_port(env.ws_port, 100)
  let out = body(env)
  stop_guest(guest)
  let _ = simplifile.delete(root)
  out
}

fn wait_for_port(port: Int, attempts: Int) -> Nil {
  case tcp_request(port, <<"ping\n":utf8>>, 300) {
    // Any answer - even a closed connection - means something is listening.
    Ok(_) -> Nil
    Error(reason) ->
      case string.contains(reason, "econnrefused") && attempts > 0 {
        True -> {
          process.sleep(100)
          wait_for_port(port, attempts - 1)
        }
        False -> Nil
      }
  }
}

fn start_clients(env: Env, _unused: Int) -> Clients {
  ws_run(env.ws_port, env.connections, 50)
}

fn build_release(dir: String, vsn: String, overrides: List(String)) -> Nil {
  let src = dir <> "/src"
  let ebin = dir <> "/" <> app <> "/ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(src)
  let assert Ok(Nil) = simplifile.create_directory_all(ebin)
  copy_erl_files(filepath.join(fixtures, "common"), src)
  list.each(overrides, fn(name) {
    // Overrides layer over `common/` in order - later wins.
    copy_erl_files(filepath.join(fixtures, name), src)
  })
  let modules = compile_all(ebin, src)
  let app_file =
    "{application, "
    <> app
    <> ", [\n  {description, \"\"},\n  {vsn, \""
    <> vsn
    <> "\"},\n  {applications, [kernel, stdlib]},\n  {modules, ["
    <> string.join(modules, ", ")
    <> "]},\n  {registered, []}\n]}.\n"
  let assert Ok(Nil) = simplifile.write(ebin <> "/" <> app <> ".app", app_file)
  Nil
}

fn copy_erl_files(from: String, to: String) -> Nil {
  let assert Ok(entries) = simplifile.read_directory(from)
  entries
  |> list.filter(fn(e) { string.ends_with(e, ".erl") })
  |> list.each(fn(e) {
    let assert Ok(Nil) =
      simplifile.copy_file(at: filepath.join(from, e), to: filepath.join(to, e))
    Nil
  })
}

/// Compiles every `.erl` in `src` into `ebin`; returns the module names.
fn compile_all(ebin: String, src: String) -> List(String) {
  let assert Ok(entries) = simplifile.read_directory(src)
  let files = list.filter(entries, fn(e) { string.ends_with(e, ".erl") })
  let assert Ok(result) =
    shell.run(
      command: "erlc",
      args: list.append(
        ["-o", ebin],
        list.map(files, fn(f) { filepath.join(src, f) }),
      ),
      cwd: None,
      env: [],
      timeout_ms: Some(60_000),
    )
  let assert 0 = result.exit_code
    as { "erlc failed compiling " <> src <> ": " <> result.output }
  list.map(files, fn(f) { string.drop_end(f, 4) })
}

fn test_gate(window_ms: Int) -> hot_upgrade.GateConfig {
  hot_upgrade.GateConfig(
    ..hot_upgrade.default_gate_config(),
    window_ms:,
    poll_ms: 100,
    probe_timeout_ms: 500,
    max_lost_ratio: 0.0,
    connections: Some(#("ws_health", "connections")),
    health: Some(#("ws_health", "check")),
  )
}

/// Diffs `env.releases[i]` against the release currently running and
/// packages the upgrade with a short test gate window.
fn package(
  env: Env,
  from_dir: String,
  to_dir: String,
  new_vsn: String,
  window_ms: Int,
) -> BitArray {
  let work_dir =
    env.root
    <> "/work-"
    <> string.replace(new_vsn, ".", "_")
    <> uuid.v4_string()
  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: from_dir,
      new_shipment_dir: to_dir,
      release_app: app,
      work_dir:,
    )
  assert report.verdict == hotupgrade.Upgradable
  let tar = work_dir <> ".tar.gz"
  let assert Ok(Nil) =
    hot_upgrade.package_upgrade(
      report,
      work_dir,
      app,
      new_vsn,
      test_gate(window_ms),
      tar,
    )
  let assert Ok(bytes) = simplifile.read_bits(tar)
  bytes
}

/// Which shipment dir is `vsn`? Release i is built as version `1.0.i`.
fn dir_for(env: Env, vsn: String) -> String {
  let assert Ok(i) =
    string.split(vsn, ".") |> list.last |> result.try(int.parse)
  let assert Ok(dir) = list.drop(env.releases, i) |> list.first
  dir
}

fn request(
  env: Env,
  cur: String,
  new_dir: String,
  new_vsn: String,
  window_ms: Int,
) {
  let bytes = package(env, dir_for(env, cur), new_dir, new_vsn, window_ms)
  let header =
    "HOTUPGRADE "
    <> app
    <> " "
    <> cur
    <> " "
    <> new_vsn
    <> " "
    <> int.to_string(bit_array.byte_size(bytes))
    <> "\n"
  bit_array.append(bit_array.from_string(header), bytes)
}

fn upgrade(
  env: Env,
  cur: String,
  new_dir: String,
  new_vsn: String,
) -> List(String) {
  await_upgrade(upgrade_async(env, cur, new_dir, new_vsn))
}

fn upgrade_async(
  env: Env,
  cur: String,
  new_dir: String,
  new_vsn: String,
) -> UpgradeRef {
  ffi_upgrade_async(env.agent_port, request(env, cur, new_dir, new_vsn, 1500))
}

fn await_upgrade(ref: UpgradeRef) -> List(String) {
  let assert Ok(raw) = ffi_upgrade_await(ref, 120_000)
  let lines =
    list.map(raw, fn(bits) {
      let assert Ok(s) = bit_array.to_string(bits)
      s
    })
  io.println("--- upgrade events ---
" <> string.join(
    lines,
    "
",
  ))
  lines
}

fn assert_final(lines: List(String), prefix: String) -> Nil {
  let assert Ok(last) = list.last(lines)
  let assert True = string.starts_with(last, prefix)
    as {
      "expected the final line to start with "
      <> prefix
      <> " but the upgrade said:\n"
      <> string.join(lines, "\n")
    }
  Nil
}

fn has_event(lines: List(String), phase: String) -> Bool {
  list.any(lines, fn(l) { string.starts_with(l, "EVENT " <> phase) })
}

fn stats_of(clients: Clients) -> List(#(String, Int)) {
  ws_stats(clients)
}

fn stat(stats: List(#(String, Int)), key: String) -> Int {
  list.key_find(stats, key) |> result.unwrap(0)
}

fn wait_for_tag(clients: Clients, tag: String, budget_ms: Int) -> Nil {
  case list.contains(ws_tags(clients), tag), budget_ms <= 0 {
    True, _ -> Nil
    False, True -> panic as { "no client ever saw server version " <> tag }
    False, False -> {
      process.sleep(50)
      wait_for_tag(clients, tag, budget_ms - 50)
    }
  }
}

// ------------------------------------------------------------------- FFI

type UpgradeRef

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
  payload: BitArray,
  timeout_ms: Int,
) -> Result(BitArray, String)

@external(erlang, "hot_upgrade_test_ffi", "upgrade_async")
fn ffi_upgrade_async(port: Int, request: BitArray) -> UpgradeRef

@external(erlang, "hot_upgrade_test_ffi", "upgrade_await")
fn ffi_upgrade_await(
  ref: UpgradeRef,
  timeout_ms: Int,
) -> Result(List(BitArray), String)

@external(erlang, "hot_upgrade_ws_client", "run")
fn ws_run(port: Int, connections: Int, interval_ms: Int) -> Clients

@external(erlang, "hot_upgrade_ws_client", "stop")
fn ws_stop(clients: Clients) -> List(#(String, Int))

@external(erlang, "hot_upgrade_ws_client", "stats")
fn ws_stats(clients: Clients) -> List(#(String, Int))

@external(erlang, "hot_upgrade_ws_client", "tags")
fn ws_tags(clients: Clients) -> List(String)

@external(erlang, "hot_upgrade_ws_client", "command_all")
fn ws_command(clients: Clients, text: String) -> List(String)

@external(erlang, "hot_upgrade_ws_client", "command_subset")
fn ws_command_subset(
  clients: Clients,
  skip: Int,
  count: Int,
  text: String,
) -> List(String)

@external(erlang, "hot_upgrade_ws_client", "cast_subset")
fn ws_cast_subset(clients: Clients, skip: Int, count: Int, text: String) -> Nil

// ------------------------------------------------- state migration units

/// Every `code_change/3` converts state both ways - the step-2 unit tests.
/// An *upgrade* runs the newer module's `code_change`; a *downgrade* runs
/// the **older** module's (OTP calls `code_change` in whichever code was
/// just loaded), so each round trip below pairs the two real versions.
pub fn state_migrations_convert_both_directions_test() {
  let root = "/tmp/gooey-migration-units-" <> uuid.v4_string()
  let v1 = migration_dir(root, "v1", ["v1"])
  let v2 = migration_dir(root, "v2", ["v1", "v2_add_function"])
  let v3 = migration_dir(root, "v3", ["v1", "v3_state_change"])
  let v4 = migration_dir(root, "v4", ["v1", "v3_state_change", "v4_broken"])

  let s1 = "{state, 1, sock, 7, <<>>}"
  let s2 = "{state, 2, sock, 7, <<>>, <<\"default\">>}"
  let s3 = "{state, 3, sock, 7, <<>>, <<\"default\">>, 0}"

  // v2 changes no state: identity, both ways.
  assert converts(v2, "vsn", s1, s1)
  assert converts(v2, "{down, vsn}", s1, s1)
  // v1 -> v2-shape (adds `label`), and back down through the *old* code.
  assert converts(v3, "vsn", s1, s2)
  assert converts(v1, "{down, vsn}", s2, s1)
  // v2-shape -> v3-shape (adds `seen`), and back.
  assert converts(v4, "vsn", s2, s3)
  assert converts(v3, "{down, vsn}", s3, s2)
  // A version-skipping migration converts in one hop, and the old code
  // still knows how to drop *all* the fields it has never heard of.
  assert converts(v4, "vsn", s1, s3)
  assert converts(v1, "{down, vsn}", s3, s1)
  // Migrating an already-migrated state is a no-op (an interrupted or
  // repeated upgrade can't double-apply a field).
  assert converts(v3, "vsn", s2, s2)
  assert converts(v4, "vsn", s3, s3)
  let _ = simplifile.delete(root)
  Nil
}

fn migration_dir(
  root: String,
  name: String,
  overrides: List(String),
) -> String {
  let dir = root <> "/" <> name
  build_release(dir, "1.0.0", overrides)
  dir <> "/" <> app <> "/ebin"
}

/// Runs `ws_conn:code_change(Vsn, State, [])` from the given version's
/// compiled code in a fresh node and compares the result to `expected`
/// (all three written as Erlang terms) *inside* Erlang, so no term
/// printing has to round-trip through Gleam strings.
fn converts(
  ebin: String,
  vsn: String,
  state: String,
  expected: String,
) -> Bool {
  let expr =
    "{ok, S} = ws_conn:code_change("
    <> vsn
    <> ", "
    <> state
    <> ", []), io:format(\"~p\", [S =:= "
    <> expected
    <> "])."
  let assert Ok(result) =
    shell.run(
      command: "erl",
      args: ["-noshell", "-pa", ebin, "-eval", expr, "-s", "init", "stop"],
      cwd: None,
      env: [],
      timeout_ms: Some(30_000),
    )
  string.trim(result.output) == "true"
}
