//// Real, fixture-based tests for `hot_upgrade.gleam`'s own two
//// pieces `hot_upgrade_agent_test.gleam` doesn't cover (that file
//// boots the guest agent by hand, bypassing `stage_guest_agent`'s own
//// compile+entrypoint-patch step entirely, and reads the package tar
//// only by feeding it straight to the real agent, never inspecting
//// its own contents directly): staging the guest agent into a
//// shipment directory, and building the actual hot-upgrade package
//// tarball. No Postgres/Garage/node-agent needed - pure filesystem
//// and the real `erlc`/`tar`, the same scope
//// `deploy/rootfs_builder.gleam`'s own doc comment draws around what
//// needs the full toolchain versus what doesn't.

import control_plane/build/shell
import control_plane/build/tar_ffi
import control_plane/hot_upgrade
import control_plane/hotupgrade
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile
import youid/uuid

const guest_agent_source_path = "priv/guest_agent/gooey_upgrade_agent.erl"

pub fn stage_guest_agent_compiles_the_agent_and_patches_entrypoint_test() {
  let release_dir = "/tmp/gooey-stage-agent-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(release_dir)
  let entrypoint_path = release_dir <> "/entrypoint.sh"
  let assert Ok(Nil) =
    simplifile.write(
      entrypoint_path,
      "#!/bin/sh\nset -eu\nBASE=$(dirname \"$0\")\nexec erl -pa \"$BASE\"/*/ebin -eval \"testapp@@main:run(testapp)\" -noshell -extra \"$@\"\n",
    )

  let assert Ok(Nil) =
    hot_upgrade.stage_guest_agent(release_dir, guest_agent_source_path)

  let assert Ok(True) =
    simplifile.is_file(
      release_dir <> "/gooey_agent/ebin/gooey_upgrade_agent.beam",
    )

  let assert Ok(patched) = simplifile.read(entrypoint_path)
  assert string.contains(
    patched,
    "-eval \"gooey_upgrade_agent:start(), gooey_observe_agent:start(), testapp@@main:run(testapp)\"",
  )
  let assert Ok(True) =
    simplifile.is_file(release_dir <> "/gooey_agent/ebin/gooey_observe.beam")
  let assert Ok(True) =
    simplifile.is_file(
      release_dir <> "/gooey_agent/ebin/gooey_observe_agent.beam",
    )

  // Idempotent: staging an already-staged release dir a second time
  // doesn't double the prefix.
  let assert Ok(Nil) =
    hot_upgrade.stage_guest_agent(release_dir, guest_agent_source_path)
  let assert Ok(patched_again) = simplifile.read(entrypoint_path)
  assert count_occurrences(patched_again, "gooey_upgrade_agent:start()") == 1
  assert count_occurrences(patched_again, "gooey_observe_agent:start()") == 1

  // A release staged before the observe agent existed gets just the
  // missing half.
  let assert Ok(Nil) =
    simplifile.write(
      entrypoint_path,
      "#!/bin/sh
exec erl -eval \"gooey_upgrade_agent:start(), testapp@@main:run(testapp)\" -noshell
",
    )
  let assert Ok(Nil) =
    hot_upgrade.stage_guest_agent(release_dir, guest_agent_source_path)
  let assert Ok(upgraded) = simplifile.read(entrypoint_path)
  assert count_occurrences(upgraded, "gooey_upgrade_agent:start()") == 1
  assert count_occurrences(upgraded, "gooey_observe_agent:start()") == 1

  let _ = simplifile.delete(release_dir)
  Nil
}

pub fn package_upgrade_produces_a_tar_the_guest_agent_can_extract_test() {
  let root = "/tmp/gooey-package-upgrade-test-" <> uuid.v4_string()
  let old_dir = root <> "/old"
  let new_dir = root <> "/new"
  let work_dir = root <> "/work"

  build_shipment_app(old_dir, "pkgapp", "1.0.0", [#("pkgmod", pkgmod_v1)])
  build_shipment_app(new_dir, "pkgapp", "1.0.1", [#("pkgmod", pkgmod_v2)])

  let assert Ok(report) =
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app: "pkgapp",
      work_dir:,
    )
  assert report.verdict == hotupgrade.Upgradable

  let tar_path = root <> "/package.tar.gz"
  let assert Ok(Nil) =
    hot_upgrade.package_upgrade(
      report,
      work_dir,
      "pkgapp",
      "1.0.1",
      hot_upgrade.default_gate_config(),
      tar_path,
    )

  let extract_dir = root <> "/extracted"
  let assert Ok(Nil) = simplifile.create_directory_all(extract_dir)
  let assert Ok(bytes) = simplifile.read_bits(tar_path)
  let assert Ok(Nil) = tar_ffi.extract(bytes, extract_dir)

  let assert Ok(True) = simplifile.is_file(extract_dir <> "/start.rel")
  let assert Ok(True) = simplifile.is_file(extract_dir <> "/start.boot")
  let assert Ok(True) = simplifile.is_file(extract_dir <> "/start.script")
  let assert Ok(True) = simplifile.is_file(extract_dir <> "/relup")
  let assert Ok(True) =
    simplifile.is_file(extract_dir <> "/apps/pkgapp-1.0.1/ebin/pkgapp.app")
  let assert Ok(True) =
    simplifile.is_file(extract_dir <> "/apps/pkgapp-1.0.1/ebin/pkgmod.beam")

  let _ = simplifile.delete(root)
  Nil
}

fn count_occurrences(haystack: String, needle: String) -> Int {
  string.split(haystack, needle) |> list.length() |> fn(n) { n - 1 }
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

const pkgmod_v1 = "-module(pkgmod).
-export([greet/0]).
greet() -> \"hello v1\".
"

const pkgmod_v2 = "-module(pkgmod).
-export([greet/0]).
greet() -> \"hello v2\".
"
