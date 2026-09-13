//// Building a per-release rootfs image - `image-pipeline/rootfs/
//// build-rootfs.sh`'s own job: staging busybox + init + one release's
//// `gleam export erlang-shipment` output and formatting it directly
//// into an ext4 image (see that script's own comment). Unlike the
//// kernel and erts-drive images (identical for every deploy, every
//// node), the rootfs is per-*release*: `image-pipeline/init/src/
//// main.rs` execs `/release/entrypoint.sh` directly, so a fresh image
//// has to be built for every deploy of a new release.
////
//// A function type (`Build`), not a single hardcoded implementation -
//// matching the "inject the boundary that needs an unavailable
//// resource" pattern already used throughout this codebase
//// (`build/shell.gleam`'s own callers inject `env`/`cwd`,
//// `clustering/node_connector.gleam`'s `ConnectFn`, node-agent's own
//// `Launcher` trait). Actually running `build-rootfs.sh` needs a
//// pre-built `init` binary, a statically-linked `busybox`, and a
//// vendored Erlang shared-library closure
//// (`image-pipeline/erlang/build.sh`'s own multi-stage Docker build
//// output) all staged on whatever host runs this - real, heavy
//// toolchain output this task doesn't own producing (that's
//// image-pipeline's own already-"Done" task, with its own Makefile
//// and its own separate verification - see that component's docs).
//// `real_build` wires the actual script for a host that has all of
//// that staged; `control_plane/deploy.gleam` takes a `Build` function
//// so a test (or a control-plane host without the full image-pipeline
//// toolchain staged) can inject a fake one instead, without changing
//// the deploy orchestration's own shape.

import control_plane/build/shell
import gleam/option.{None, Some}
import simplifile

pub type BuildError {
  ScriptFailed(exit_code: Int, output: String)
  ScriptNotFound
  ScriptTimedOut
  OutputMissing(path: String)
}

/// Builds a rootfs ext4 image from `release_dir` (a `gleam export
/// erlang-shipment` output directory - the same shape
/// `build/orchestrate.gleam` already produces and unpacks), writing it
/// to `out_path`. Implementations are expected to leave nothing behind
/// at `out_path` on failure, so a caller never mistakes a failed build
/// for a stale successful one.
pub type Build =
  fn(String, String) -> Result(Nil, BuildError)

/// The real implementation: shells out to `image-pipeline/rootfs/
/// build-rootfs.sh`, exactly as `build/sandbox.gleam` already shells
/// out to `docker`/`gleam` for the app build step itself - reusing a
/// tested script via a real subprocess, not reimplementing its
/// mkfs/staging logic in Gleam. `image_pipeline_dir` is that
/// checkout's root (containing `rootfs/build-rootfs.sh` and the `out/`
/// directory `init`/`busybox`/`erlang/build.sh` stage their outputs
/// into). This function assumes those prerequisite builds have already
/// been run (`make init busybox erlang`, see
/// `image-pipeline/Makefile`) and reports a clear `ScriptFailed`
/// (carrying `build-rootfs.sh`'s own stderr) if they haven't, rather
/// than trying to build them itself - that's a slow, separate concern
/// (a full Erlang/OTP toolchain build) this function has no business
/// owning on every single deploy.
///
/// **Not exercised end-to-end in this repo's own dev/CI sandbox**: it
/// needs a statically-linked `busybox` and a real vendored Erlang/OTP
/// build staged first, and neither is built in this environment (no
/// C cross-toolchain / Docker-based OTP build run here - see
/// `image-pipeline/docs/design.md` for that component's own, separate
/// verification of the pieces this depends on).
/// `test/control_plane/deploy_test.gleam` injects a fake `Build`
/// instead (see this module's own doc comment) rather than silently
/// skip verifying the rest of the deploy pipeline over this one,
/// environment-specific gap - matching node-agent's own precedent of
/// naming exactly what couldn't be verified here rather than eliding
/// it.
pub fn real_build(image_pipeline_dir image_pipeline_dir: String) -> Build {
  fn(release_dir: String, out_path: String) -> Result(Nil, BuildError) {
    let script_path = image_pipeline_dir <> "/rootfs/build-rootfs.sh"
    case simplifile.is_file(script_path) {
      Ok(True) -> run_build_script(script_path, release_dir, out_path)
      _ -> Error(ScriptNotFound)
    }
  }
}

fn run_build_script(
  script_path: String,
  release_dir: String,
  out_path: String,
) -> Result(Nil, BuildError) {
  case
    shell.run(
      command: "bash",
      args: [script_path, "-o", out_path],
      cwd: None,
      env: [#("RELEASE_DIR", release_dir)],
      timeout_ms: Some(120_000),
    )
  {
    Ok(shell.CommandResult(0, _output)) -> confirm_output(out_path)
    Ok(shell.CommandResult(code, output)) -> Error(ScriptFailed(code, output))
    Error(shell.ExecutableNotFound(_)) -> Error(ScriptNotFound)
    Error(shell.TimedOut(_)) -> Error(ScriptTimedOut)
  }
}

fn confirm_output(out_path: String) -> Result(Nil, BuildError) {
  case simplifile.is_file(out_path) {
    Ok(True) -> Ok(Nil)
    _ -> Error(OutputMissing(out_path))
  }
}
