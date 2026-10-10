//// Exports the automatic-rollback fixture (`test-fixtures/rollback_app`)
//// for the bare-metal check (`node-agent/verify-hot-upgrade-rollback.sh`,
//// run on a real Firecracker VM by `.github/workflows/node-agent-bare-metal.yml`).
//// Not a test - run it with
//// `GOOEY_BARE_METAL_OUT=<dir> gleam run -m control_plane/hot_upgrade_rollback_bare_metal_fixtures`
//// from `control-plane/`. Writes:
////
////   release/               the 1.0.0 shipment, guest agent staged, to bake
////                          into a rootfs as /release
////   packages/<vsn>.tar.gz  one upgrade package per line of `plan.txt`
////   plan.txt               `<current> <new> <expected status> <after>` per
////                          line, applied in order to one VM
////
//// Every package upgrades 1.0.0 (each broken one is rolled back, so the
//// node is back on 1.0.0 for the next), each to its own version. `after`
//// says what the node should look like afterwards: `kept` (rolled back in
//// place, the counter intact), `reset` (OTP restarted the node in place),
//// `restart` (the node went away - restart the VM), `upgraded` (committed).

import control_plane/hot_upgrade
import control_plane/hot_upgrade_ws_fixtures as fixtures
import envoy
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import simplifile

const fixture_root = "test-fixtures/rollback_app"

const app = "rbapp"

/// The fixture's control port inside the VM (`rbapp_ctl`).
const ctl_port = "8081"

type Step {
  Step(vsn: String, variant: String, expect: String, after: String)
}

pub fn main() -> Nil {
  let assert Ok(out) = envoy.get("GOOEY_BARE_METAL_OUT")
    as "set GOOEY_BARE_METAL_OUT to the output directory"
  let _ = simplifile.delete(out)
  let shipments = out <> "/shipments"

  let steps = [
    Step("1.0.1", "v2_unhealthy", "rolled_back", "kept"),
    Step("1.0.2", "v2_crash_loop", "rolled_back", "kept"),
    Step("1.0.3", "v2_hang", "rolled_back", "kept"),
    Step("1.0.4", "v2_code_change_crash", "rolled_back", "reset"),
    Step("1.0.5", "v2_halt", "lost", "restart"),
    Step("1.0.6", "v2_ok", "permanent", "upgraded"),
  ]

  build(shipments <> "/1.0.0", "1.0.0", ["v1"])
  let release = out <> "/release"
  let assert Ok(Nil) = simplifile.copy_directory(shipments <> "/1.0.0", release)
  let assert Ok(Nil) =
    hot_upgrade.stage_guest_agent(release, fixtures.agent_source)

  let assert Ok(Nil) = simplifile.create_directory_all(out <> "/packages")
  list.each(steps, fn(step) {
    let dir = shipments <> "/" <> step.vsn
    build(dir, step.vsn, ["v1", step.variant])
    let staged = out <> "/staged/" <> step.vsn
    let assert Ok(Nil) = simplifile.copy_directory(dir, staged)
    let assert Ok(Nil) =
      hot_upgrade.stage_guest_agent(staged, fixtures.agent_source)
    let tar =
      fixtures.package_app(
        app,
        shipments <> "/1.0.0",
        staged,
        step.vsn,
        gate(),
        out <> "/work/" <> step.vsn,
      )
    let assert Ok(Nil) =
      simplifile.copy_file(tar, out <> "/packages/" <> step.vsn <> ".tar.gz")
    Nil
  })

  let plan =
    steps
    |> list.map(fn(s) { string.join(["1.0.0", s.vsn, s.expect, s.after], " ") })
    |> string.join("\n")
  let assert Ok(Nil) = simplifile.write(out <> "/plan.txt", plan <> "\n")
  io.println("bare-metal rollback fixtures written to " <> out)
}

fn build(dir: String, vsn: String, overrides: List(String)) -> Nil {
  fixtures.build_app(dir, app, vsn, fixture_root, overrides, Some("rbapp_app"))
  let assert Ok(Nil) = simplifile.delete(dir <> "/src")
  let assert Ok(Nil) = simplifile.write(dir <> "/entrypoint.sh", entrypoint())
  Nil
}

/// A 5s soak window: long enough to be meaningful on a 1-vCPU guest,
/// short enough for six upgrades in one run.
fn gate() -> hot_upgrade.GateConfig {
  hot_upgrade.GateConfig(
    ..hot_upgrade.default_gate_config(),
    window_ms: 5000,
    poll_ms: 200,
    grace_ms: 500,
    health_failures: 3,
    health_timeout_ms: 1000,
    max_restarts: 3,
    restart_window_ms: 5000,
    health: Some(#("rbapp_health", "check")),
  )
}

/// Shaped like `gleam export erlang-shipment`'s own entrypoint.sh (see
/// `hot_upgrade_bare_metal_fixtures`), starting the fixture's control
/// port and the application.
fn entrypoint() -> String {
  "#!/bin/sh
set -eu

BASE=$(dirname \"$0\")
COMMAND=\"${1-default}\"

run() {
  exec erl \\
    -pa \"$BASE\"/*/ebin \\
    -eval \"{ok, _} = rbapp_ctl:start(" <> ctl_port <> "), {ok, _} = application:ensure_all_started(rbapp), io:format(\\\"rbapp: up~n\\\")\" \\
    -noshell \\
    -extra \"$@\"
}

case \"$COMMAND\" in
run)
  shift
  run \"$@\"
  ;;
*)
  echo \"usage: entrypoint.sh run\" >&2
  exit 1
  ;;
esac
"
}
