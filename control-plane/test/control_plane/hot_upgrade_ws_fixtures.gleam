//// Builds the WebSocket fixture app (`test-fixtures/ws_app`) into
//// shipment directories and packages hot upgrades between them - shared
//// by the in-process harness (`hot_upgrade_connections_test`) and the
//// bare-metal exporter (`hot_upgrade_bare_metal_fixtures`), so both
//// exercise the exact same releases and the production
//// `hotupgrade.diff_releases` + `hot_upgrade.package_upgrade` pipeline.

import control_plane/build/shell
import control_plane/hot_upgrade
import control_plane/hotupgrade
import filepath
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile

pub const fixtures = "test-fixtures/ws_app"

pub const agent_source = "priv/guest_agent/gooey_upgrade_agent.erl"

pub const app = "wsapp"

/// Builds a shipment at `dir` (`<dir>/wsapp/ebin`) from `common/` with each
/// fixture directory in `overrides` layered on top, in order - later wins.
pub fn build_release(dir: String, vsn: String, overrides: List(String)) -> Nil {
  let src = dir <> "/src"
  let ebin = dir <> "/" <> app <> "/ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(src)
  let assert Ok(Nil) = simplifile.create_directory_all(ebin)
  copy_erl_files(filepath.join(fixtures, "common"), src)
  list.each(overrides, fn(name) {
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
pub fn compile_all(ebin: String, src: String) -> List(String) {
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

/// A gate that watches the fixture's own connection registry and health
/// function, and tolerates no lost connections at all.
pub fn gate(window_ms: Int) -> hot_upgrade.GateConfig {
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

/// Diffs `from_dir` against `to_dir` and writes the upgrade package to
/// `<work_dir>.tar.gz`, returning that path.
pub fn package(
  from_dir: String,
  to_dir: String,
  new_vsn: String,
  gate: hot_upgrade.GateConfig,
  work_dir: String,
) -> String {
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
    hot_upgrade.package_upgrade(report, work_dir, app, new_vsn, gate, tar)
  tar
}
