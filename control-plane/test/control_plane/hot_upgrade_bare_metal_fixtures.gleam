//// Exports the WebSocket fixture app for the bare-metal hot-upgrade check
//// (`node-agent/verify-hot-upgrade.sh`, run on a real Firecracker VM by
//// `.github/workflows/node-agent-bare-metal.yml`). Not a test - run it
//// with `GOOEY_BARE_METAL_OUT=<dir> gleam run -m control_plane/hot_upgrade_bare_metal_fixtures`
//// from `control-plane/`. Writes:
////
////   release/            the 1.0.0 shipment, guest agent staged, ready to
////                       be baked into a rootfs as /release
////   packages/<vsn>.tar.gz  one upgrade package per step of `plan.txt`
////   plan.txt            `<current> <new> <expected status> <expected tag>`
////                       per line, applied in order to one running VM
////
//// Packages are built the way `hot_upgrade.deploy_hot` builds them: the
//// old shipment as built, the new one with the guest agent staged.

import control_plane/hot_upgrade
import control_plane/hot_upgrade_ws_fixtures as fixtures
import envoy
import gleam/io
import gleam/list
import gleam/string
import simplifile

/// The port the fixture listens on inside the VM.
const ws_port = "8080"

/// Long enough to be meaningful on a 1-vCPU guest, short enough to keep
/// the whole run to a couple of minutes.
const window_ms = 5000

type Step {
  Step(from: String, to: String, expect: String, tag: String)
}

pub fn main() -> Nil {
  let assert Ok(out) = envoy.get("GOOEY_BARE_METAL_OUT")
    as "set GOOEY_BARE_METAL_OUT to the output directory"
  let _ = simplifile.delete(out)
  let shipments = out <> "/shipments"

  let releases = [
    #("1.0.0", ["v1"]),
    #("1.0.1", ["v1", "v2_add_function"]),
    #("1.0.2", ["v1", "v3_state_change"]),
    #("1.0.3", ["v1", "v3_state_change", "v5_unhealthy"]),
  ]
  list.each(releases, fn(release) {
    let #(vsn, overrides) = release
    let dir = shipments <> "/" <> vsn
    fixtures.build_release(dir, vsn, overrides)
    let assert Ok(Nil) = simplifile.delete(dir <> "/src")
    let assert Ok(Nil) = simplifile.write(dir <> "/entrypoint.sh", entrypoint())
    Nil
  })

  let release = out <> "/release"
  let assert Ok(Nil) = simplifile.copy_directory(shipments <> "/1.0.0", release)
  let assert Ok(Nil) =
    hot_upgrade.stage_guest_agent(release, fixtures.agent_source)

  let steps = [
    // Adds a function; no state change.
    Step("1.0.0", "1.0.1", "permanent", "v2"),
    // Changes every connection's state shape, back to back with the first.
    Step("1.0.1", "1.0.2", "permanent", "v3"),
    // Loads fine but the app's health check fails: must roll back to 1.0.2.
    Step("1.0.2", "1.0.3", "rolled_back", "v3"),
  ]
  let assert Ok(Nil) = simplifile.create_directory_all(out <> "/packages")
  list.each(steps, fn(step) {
    let staged = out <> "/staged/" <> step.to
    let assert Ok(Nil) =
      simplifile.copy_directory(shipments <> "/" <> step.to, staged)
    let assert Ok(Nil) =
      hot_upgrade.stage_guest_agent(staged, fixtures.agent_source)
    let tar =
      fixtures.package(
        shipments <> "/" <> step.from,
        staged,
        step.to,
        fixtures.gate(window_ms),
        out <> "/work/" <> step.to,
      )
    let assert Ok(Nil) =
      simplifile.copy_file(tar, out <> "/packages/" <> step.to <> ".tar.gz")
    Nil
  })

  let plan =
    steps
    |> list.map(fn(s) { string.join([s.from, s.to, s.expect, s.tag], " ") })
    |> string.join("\n")
  let assert Ok(Nil) = simplifile.write(out <> "/plan.txt", plan <> "\n")
  io.println("bare-metal hot-upgrade fixtures written to " <> out)
}

/// Shaped like `gleam export erlang-shipment`'s own entrypoint.sh, so
/// `hot_upgrade.stage_guest_agent` patches it exactly as it would a real
/// app's, and init runs it the same way (`sh entrypoint.sh run`).
fn entrypoint() -> String {
  "#!/bin/sh
set -eu

BASE=$(dirname \"$0\")
COMMAND=\"${1-default}\"

run() {
  exec erl \\
    -pa \"$BASE\"/*/ebin \\
    -eval \"ws_boot:start(" <> ws_port <> "), io:format(\\\"wsapp: listening on " <> ws_port <> ", interfaces ~p~n\\\", [inet:getifaddrs()])\" \\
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
