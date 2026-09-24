//// Diff-time safety classifications added for connection draining
//// (docs/hot-upgrade-deploy.md, "Connection-draining safeguards"):
//// native code forces a cold deploy, a hand-rolled `sys` process gets
//// the `update` (not bare `load_module`) instruction, and a process
//// loop that recurses locally is flagged. Same real-`erlc` fixture
//// approach as `hotupgrade_test.gleam`, compiled `+debug_info` because
//// the local-loop check reads abstract code (gleam always embeds it).

import control_plane/build/shell
import control_plane/hotupgrade
import control_plane/hotupgrade/module_diff
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile
import youid/uuid

pub fn a_module_with_an_on_load_nif_hook_is_blocked_test() {
  let old =
    "-module(natmod).\n-on_load(init/0).\n-export([f/0]).\ninit() -> ok.\nf() -> 1.\n"
  let new =
    "-module(natmod).\n-on_load(init/0).\n-export([f/0]).\ninit() -> ok.\nf() -> 2.\n"
  let #(root, old_dir, new_dir, work_dir) =
    fixture("natapp", "natmod", old, new)

  let assert Ok(report) = diff("natapp", old_dir, new_dir, work_dir)
  let assert hotupgrade.RequiresColdDeploy(blocking) = report.verdict
  assert list.contains(blocking, #("natapp", "natmod", module_diff.NativeCode))
  assert report.relup_path == None
  let _ = simplifile.delete(root)
  Nil
}

pub fn a_module_calling_load_nif_is_blocked_test() {
  let old =
    "-module(nifcall).\n-export([load/0]).\nload() -> erlang:load_nif(\"x\", 0).\n"
  let new =
    "-module(nifcall).\n-export([load/0]).\nload() -> erlang:load_nif(\"y\", 0).\n"
  let #(root, old_dir, new_dir, work_dir) =
    fixture("nifapp", "nifcall", old, new)

  let assert Ok(report) = diff("nifapp", old_dir, new_dir, work_dir)
  let assert hotupgrade.RequiresColdDeploy(blocking) = report.verdict
  assert list.contains(blocking, #("nifapp", "nifcall", module_diff.NativeCode))
  let _ = simplifile.delete(root)
  Nil
}

pub fn a_hand_rolled_sys_process_gets_an_update_instruction_test() {
  // No gen_server behaviour, but it implements `system_code_change/4` -
  // exactly what a `proc_lib` + `sys` process (a gleam_otp actor) does -
  // so its state has to be migrated: `update`, not a bare `load_module`.
  let old =
    "-module(sysproc).\n-export([f/0, system_code_change/4]).\nf() -> 1.\nsystem_code_change(S, _M, _Old, _Extra) -> {ok, S}.\n"
  let new =
    "-module(sysproc).\n-export([f/0, system_code_change/4]).\nf() -> 2.\nsystem_code_change(S, _M, _Old, _Extra) -> {ok, S}.\n"
  let #(root, old_dir, new_dir, work_dir) =
    fixture("sysapp", "sysproc", old, new)

  let assert Ok(report) = diff("sysapp", old_dir, new_dir, work_dir)
  assert report.verdict == hotupgrade.Upgradable
  let assert [module_diff.ModuleDiff("sysproc", module_diff.UpdateAdvanced, _)] =
    changed(report, "sysapp")
  let _ = simplifile.delete(root)
  Nil
}

pub fn a_process_loop_that_recurses_locally_is_flagged_test() {
  let old =
    "-module(looper).\n-export([loop/1]).\nloop(N) ->\n    receive\n        inc -> loop(N + 1);\n        stop -> ok\n    end.\n"
  let new =
    "-module(looper).\n-export([loop/1]).\nloop(N) ->\n    receive\n        inc -> loop(N + 2);\n        stop -> ok\n    end.\n"
  let #(root, old_dir, new_dir, work_dir) =
    fixture("loopapp", "looper", old, new)

  let assert Ok(report) = diff("loopapp", old_dir, new_dir, work_dir)
  // Not blocking - the runtime pre-flight refuses an upgrade that would
  // actually kill such a process - but the diff names the hazard.
  assert report.verdict == hotupgrade.Upgradable
  let assert [
    module_diff.ModuleDiff("looper", module_diff.LoadModule, warnings),
  ] = changed(report, "loopapp")
  assert list.contains(warnings, module_diff.LocalLoop("loop/1"))
  let _ = simplifile.delete(root)
  Nil
}

fn changed(
  report: hotupgrade.Report,
  app: String,
) -> List(module_diff.ModuleDiff) {
  let assert Ok(app_report) = list.find(report.apps, fn(a) { a.app == app })
  case app_report.status {
    hotupgrade.AppChanged(modules) -> modules
    _ -> []
  }
}

fn diff(app: String, old_dir: String, new_dir: String, work_dir: String) {
  hotupgrade.diff_releases(
    old_shipment_dir: old_dir,
    new_shipment_dir: new_dir,
    release_app: app,
    work_dir:,
  )
}

/// A one-module app in two versions ("1.0.0", "1.0.1"), compiled with
/// `+debug_info`. Returns `#(root, old_dir, new_dir, work_dir)`.
fn fixture(app: String, module: String, old: String, new: String) {
  let root = "/tmp/gooey-hotupgrade-safety-" <> uuid.v4_string()
  build(root <> "/old", app, "1.0.0", module, old)
  build(root <> "/new", app, "1.0.1", module, new)
  #(root, root <> "/old", root <> "/new", root <> "/work")
}

fn build(
  dir: String,
  app: String,
  vsn: String,
  module: String,
  source: String,
) {
  let ebin = dir <> "/" <> app <> "/ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(ebin)
  let src = ebin <> "/" <> module <> ".erl"
  let assert Ok(Nil) = simplifile.write(src, source)
  let assert Ok(result) =
    shell.run(
      command: "erlc",
      args: ["+debug_info", "-o", ebin, src],
      cwd: None,
      env: [],
      timeout_ms: Some(30_000),
    )
  let assert 0 = result.exit_code
    as { "erlc failed for " <> module <> ": " <> result.output }
  let app_file =
    "{application, "
    <> app
    <> ", [{description, \"\"}, {vsn, \""
    <> vsn
    <> "\"}, {applications, [kernel, stdlib]}, {modules, ["
    <> module
    <> "]}, {registered, []}]}.\n"
  let assert Ok(Nil) =
    simplifile.write(
      ebin <> "/" <> app <> ".app",
      string.trim(app_file) <> "\n",
    )
  Nil
}
