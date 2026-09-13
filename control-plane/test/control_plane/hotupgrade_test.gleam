//// Fixture-based verification, per this task's own acceptance
//// criteria: a trivial change (expect a generated, valid relup), a
//// breaking gen_server state change with no `code_change/3` (expect
//// a refused relup, naming the module and why), and a supervisor
//// spec change (expect the same refusal, for the other named trap).
//// A fourth fixture - a gen_server state change *with* a real
//// `code_change/3` - proves the tool doesn't also block changes it
//// should approve, the false-positive side of the same risk.
////
//// Every fixture is a small, hand-written **plain Erlang** OTP
//// application (not Gleam) compiled fresh via `erlc` into a real
//// `gleam export erlang-shipment`-shaped directory
//// (`<app>/ebin/<app>.app` + `.beam`s) for each test. Deliberately not
//// Gleam source: `gleam_otp`'s own actor (`gleam@otp@actor.erl`) is a
//// custom process loop, not literally the `gen_server`/`supervisor`
//// behaviours this task's own brief is written in terms of ("a
//// gen_server's state record", "a supervisor's init/1") - confirmed
//// directly, not assumed, by reading that module's own source. Plain
//// Erlang gives exact, deterministic control over exactly the
//// scenarios the brief calls out, using the real vocabulary
//// (`-behaviour(gen_server)`, `code_change/3`) those scenarios are
//// actually defined in.
////
//// What this file verifies is the actual deliverable - correct
//// classification, and a real `relup` generated (or correctly
//// refused) by the real `systools:make_relup`, not simulated. What it
//// deliberately does *not* attempt - driving a live node through
//// `release_handler:install_release/1` to observe zero-downtime
//// behaviour - is the separate, still-Backlog "hot code upgrade
//// deploy strategy" task's own job: this task's brief is explicit
//// that generating the relup and performing the upgrade are two
//// different tasks, and building a live-upgrade harness here would be
//// duplicating that task's scope, not this one's.

import control_plane/build/shell
import control_plane/hotupgrade
import control_plane/hotupgrade/module_diff
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile
import youid/uuid

pub fn a_trivial_pure_function_body_change_is_upgradable_test() {
  let old_source =
    "-module(mymod).\n-export([greet/0]).\ngreet() -> \"hello v1\".\n"
  let new_source =
    "-module(mymod).\n-export([greet/0]).\ngreet() -> \"hello v2\".\n"

  let #(root, old_dir, new_dir, work_dir) =
    build_fixture("trivialapp", "1.0.0", [#("mymod", old_source)], "1.0.1", [
      #("mymod", new_source),
    ])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "trivialapp",
      work_dir:,
    )

  assert report.verdict == hotupgrade.Upgradable
  let assert Some(relup_path) = report.relup_path
  let assert Ok(relup_text) = simplifile.read(relup_path)
  assert string.contains(relup_text, "mymod")

  let assert [module_diff.ModuleDiff("mymod", module_diff.LoadModule, _)] =
    changed_modules(report, "trivialapp")

  cleanup(root)
}

pub fn a_gen_server_state_change_with_no_code_change_is_blocked_test() {
  let old_source =
    "-module(mygs).
-behaviour(gen_server).
-export([start_link/0, init/1, handle_call/3, handle_cast/2]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> {ok, {state, 0}}.
handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
"
  // The state tuple gains a field - invisible to anything that isn't
  // looking at the actual compiled shape, exactly the trap the task
  // brief calls out (Gleam records have the same problem; plain
  // Erlang records/tuples reproduce it just as well for this test).
  // No `code_change/3` exported - the missing piece this test exists
  // to catch.
  let new_source =
    "-module(mygs).
-behaviour(gen_server).
-export([start_link/0, init/1, handle_call/3, handle_cast/2]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> {ok, {state, 0, undefined}}.
handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
"

  let #(root, old_dir, new_dir, work_dir) =
    build_fixture("breakingapp", "1.0.0", [#("mygs", old_source)], "1.0.1", [
      #("mygs", new_source),
    ])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "breakingapp",
      work_dir:,
    )

  let assert hotupgrade.RequiresColdDeploy(blocking) = report.verdict
  assert list.contains(blocking, #(
    "breakingapp",
    "mygs",
    module_diff.MissingCodeChange,
  ))
  // The refusal is real, not just reported: no relup is ever written
  // for a blocked release.
  assert report.relup_path == None
  assert simplifile.is_file(work_dir <> "/relup") == Ok(False)

  cleanup(root)
}

pub fn a_gen_server_state_change_with_a_real_code_change_is_upgradable_test() {
  let old_source =
    "-module(mygs2).
-behaviour(gen_server).
-export([start_link/0, init/1, handle_call/3, handle_cast/2]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> {ok, {state, 0}}.
handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
"
  let new_source =
    "-module(mygs2).
-behaviour(gen_server).
-export([start_link/0, init/1, handle_call/3, handle_cast/2, code_change/3]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> {ok, {state, 0, undefined}}.
handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
code_change(_OldVsn, {state, Count}, _Extra) -> {ok, {state, Count, undefined}};
code_change(_OldVsn, State, _Extra) -> {ok, State}.
"

  let #(root, old_dir, new_dir, work_dir) =
    build_fixture("goodgsapp", "1.0.0", [#("mygs2", old_source)], "1.0.1", [
      #("mygs2", new_source),
    ])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "goodgsapp",
      work_dir:,
    )

  assert report.verdict == hotupgrade.Upgradable
  let assert Some(relup_path) = report.relup_path
  assert simplifile.is_file(relup_path) == Ok(True)

  let assert [module_diff.ModuleDiff("mygs2", module_diff.UpdateAdvanced, _)] =
    changed_modules(report, "goodgsapp")

  cleanup(root)
}

pub fn a_supervisor_child_spec_change_is_blocked_test() {
  let old_source =
    "-module(mysup).
-behaviour(supervisor).
-export([start_link/0, init/1]).
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) -> {ok, {{one_for_one, 5, 10}, []}}.
"
  // A child added to the supervision tree - the canonical
  // non-upgradable change this task's own brief names explicitly.
  let new_source =
    "-module(mysup).
-behaviour(supervisor).
-export([start_link/0, init/1]).
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) -> {ok, {{one_for_one, 5, 10}, [#{id => worker, start => {worker, start_link, []}}]}}.
"

  let #(root, old_dir, new_dir, work_dir) =
    build_fixture("supapp", "1.0.0", [#("mysup", old_source)], "1.0.1", [
      #("mysup", new_source),
    ])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "supapp",
      work_dir:,
    )

  let assert hotupgrade.RequiresColdDeploy(blocking) = report.verdict
  assert list.contains(blocking, #(
    "supapp",
    "mysup",
    module_diff.SupervisorChanged,
  ))
  assert report.relup_path == None

  cleanup(root)
}

pub fn an_app_with_no_beam_level_changes_is_reported_unchanged_test() {
  let source = "-module(samemod).\n-export([greet/0]).\ngreet() -> \"hello\".\n"

  let #(root, old_dir, new_dir, work_dir) =
    build_fixture("sameapp", "1.0.0", [#("samemod", source)], "1.0.0", [
      #("samemod", source),
    ])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "sameapp",
      work_dir:,
    )

  assert report.verdict == hotupgrade.Upgradable
  let assert [
    hotupgrade.AppReport(
      "sameapp",
      Some("1.0.0"),
      Some("1.0.0"),
      hotupgrade.AppUnchanged,
    ),
  ] = report.apps

  cleanup(root)
}

fn changed_modules(
  report: hotupgrade.Report,
  app: String,
) -> List(module_diff.ModuleDiff) {
  let assert Ok(app_report) = list.find(report.apps, fn(a) { a.app == app })
  case app_report.status {
    hotupgrade.AppChanged(modules) -> modules
    _ -> []
  }
}

/// Builds a fresh old+new shipment pair, each a single-app
/// `gleam export erlang-shipment`-shaped directory, compiling the
/// given `{ModuleName, ErlangSource}` pairs with the real `erlc`.
/// Returns `#(root, old_shipment_dir, new_shipment_dir, work_dir)` -
/// `root` is the single directory `cleanup` removes everything under;
/// `work_dir` is where `hotupgrade.diff_releases` itself is told to
/// write its own scratch output (the writable shipment copy,
/// synthesized `.rel` files, and `relup`), kept separate from the two
/// read-only shipment dirs this function builds.
fn build_fixture(
  app: String,
  old_vsn: String,
  old_modules: List(#(String, String)),
  new_vsn: String,
  new_modules: List(#(String, String)),
) -> #(String, String, String, String) {
  let root = "/tmp/gooey-hotupgrade-test-" <> uuid.v4_string()
  let old_dir = root <> "/old"
  let new_dir = root <> "/new"
  let work_dir = root <> "/work"

  build_shipment_app(old_dir, app, old_vsn, old_modules)
  build_shipment_app(new_dir, app, new_vsn, new_modules)

  #(root, old_dir, new_dir, work_dir)
}

fn build_shipment_app(
  shipment_dir: String,
  app: String,
  vsn: String,
  modules: List(#(String, String)),
) -> Nil {
  let ebin_dir = shipment_dir <> "/" <> app <> "/ebin"
  let assert Ok(Nil) = simplifile.create_directory_all(ebin_dir)

  list.each(modules, fn(entry) {
    let #(module_name, source) = entry
    let src_path = ebin_dir <> "/" <> module_name <> ".erl"
    let assert Ok(Nil) = simplifile.write(src_path, source)
    let assert Ok(result) =
      shell.run(
        command: "erlc",
        args: ["-o", ebin_dir, src_path],
        cwd: None,
        env: [],
        timeout_ms: Some(30_000),
      )
    let assert 0 = result.exit_code
      as { "erlc failed to compile " <> module_name <> ": " <> result.output }
    Nil
  })

  let module_names = list.map(modules, fn(entry) { entry.0 })
  let modules_text = string.join(module_names, ",\n               ")
  let app_file_text =
    "{application, "
    <> app
    <> ", [\n  {description, \"\"},\n  {vsn, \""
    <> vsn
    <> "\"},\n  {applications, [kernel, stdlib]},\n  {modules, ["
    <> modules_text
    <> "]},\n  {registered, []}\n]}.\n"
  let assert Ok(Nil) =
    simplifile.write(ebin_dir <> "/" <> app <> ".app", app_file_text)
  Nil
}

fn cleanup(root: String) -> Nil {
  let _ = simplifile.delete(root)
  Nil
}
