//// Runs `gleam deps download` and `gleam export erlang-shipment`
//// inside an isolated Docker container (image built from
//// `build-sandbox/Dockerfile`, pinned to the same gleam/OTP versions
//// this repo's own CI uses - see that Dockerfile's own comment) -
//// never on the control-plane host directly.
////
//// Treats the project being built as genuinely hostile: it's
//// compiling arbitrary user Gleam plus whatever Hex dependencies it
//// declares, which can include native/FFI code. Hardening applied at
//// the `docker run` level, all load-bearing (not just documentation):
////
////   - No secrets or control-plane environment reach the container -
////     the only `-e` is `HOME` (see below, a path, not a secret), so
////     it otherwise only has whatever the image itself bakes in.
////   - No access to other containers/services (Postgres, MinIO, ...):
////     a plain, un-networked `docker run` gets its own default bridge
////     network, isolated from anything running via docker-compose on
////     a named network - it can still reach the public internet
////     (needed for Hex), just not this host's other services.
////   - `--user <host uid>:<host gid> --cap-drop=ALL --security-opt
////     no-new-privileges` - the container never runs as root at all,
////     rather than running as root with capabilities stripped: root
////     without CAP_DAC_OVERRIDE can't write into a bind mount it
////     doesn't own (a real "Permission denied" against the bind-
////     mounted workspace was the first thing tried here, not
////     guessed), and re-adding that one capability back to make root
////     work would defeat most of the point of dropping capabilities
////     at all. Matching the *host* uid/gid (not some fixed sandbox
////     user) is what makes the bind-mounted directory look self-owned
////     to the container without needing any elevated capability.
////   - `--memory`/`--pids-limit` bound resource exhaustion from a
////     malicious or merely buggy build.
////   - A hard wall-clock timeout via `shell.run`'s own `timeout_ms` -
////     see that module's doc comment for why a timeout that actually
////     kills the process (not just stops listening to it) matters for
////     a sandbox running code this codebase doesn't trust.

import control_plane/build/shell
import filepath
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile

/// The build-sandbox image tag. Not itself a content pin - `:latest`
/// is exactly as mutable as it looks, since this is a *locally built*
/// image (`docker build -t gooey-build-sandbox:latest -f
/// build-sandbox/Dockerfile build-sandbox/`, see the root README), not
/// something pulled from a registry. `build-sandbox/Dockerfile`'s own
/// base image *is* pinned by digest, same reproducibility reasoning as
/// `image-pipeline`'s Dockerfiles - but that only fixes what a fresh
/// `docker build` produces, not this tag's own history of builds. Code
/// that needs to know whether the sandbox has actually changed (see
/// `build/hex_cache.gleam`'s artifact-cache key, which must invalidate
/// on a real toolchain change) should use `image_id`, not this
/// constant, for exactly that reason.
pub const sandbox_image = "gooey-build-sandbox:latest"

pub type SandboxOutcome {
  /// `shipment_dir` is `project_dir <> "/build/erlang-shipment"` -
  /// gleam's own fixed output location, not something this module
  /// invents. `log` is the sandbox's combined build output either way.
  SandboxOutcome(shipment_dir: String, log: String)
}

pub type SandboxError {
  /// The container ran and exited non-zero (a real compile/deps
  /// failure, not an infrastructure problem) - `log` is what it
  /// produced before failing.
  BuildFailed(exit_code: Int, log: String)
  /// `docker` itself isn't on PATH - nothing was attempted.
  DockerNotFound
  /// The build didn't finish within `timeout_ms` and was killed.
  TimedOut(partial_log: String)
}

/// Builds the project at `project_dir` (already ingested and validated
/// - see `build/project.gleam` - a plain host directory, bind-mounted
/// into the container so gleam's own `build/` output lands somewhere
/// the host can read back afterward). `timeout_ms` bounds the whole
/// sandboxed run; callers building genuinely untrusted projects should
/// always pass one (see this module's own doc comment).
pub fn run(
  project_dir project_dir: String,
  timeout_ms timeout_ms: Int,
) -> Result(SandboxOutcome, SandboxError) {
  // `docker run -v` requires an absolute host path - a relative one
  // isn't rejected, it's silently reinterpreted as a *named volume*
  // instead of a bind mount (found via a real "gleam.toml not found,
  // searched in /workspace" failure against a real relative path, not
  // guessed), leaving /workspace empty rather than erroring loudly.
  // Resolving it here protects every caller rather than requiring each
  // one to remember to pass an absolute path itself.
  let absolute_project_dir = case filepath.is_absolute(project_dir) {
    True -> project_dir
    False -> {
      let assert Ok(cwd) = simplifile.current_directory()
        as "could not determine current directory to resolve a relative project_dir"
      filepath.join(cwd, project_dir)
    }
  }

  let docker_args =
    [
      "run", "--rm", "--network", "bridge", "--cap-drop", "ALL",
      "--security-opt", "no-new-privileges", "--memory", "2g", "--pids-limit",
      "512",
    ]
    |> list.append(user_args())
    |> list.append([
      // The numeric uid docker run --user sets has no /etc/passwd
      // entry inside the container, so $HOME would otherwise resolve
      // to "/" (unwritable, not a bind mount) - gleam's own Hex cache
      // lives under $HOME/.cache and fails the same "Permission
      // denied" way the bind-mounted workspace did before --user was
      // added, for the identical reason. Not a secret, just a path
      // configuration - doesn't conflict with this sandbox's "no
      // control-plane environment reaches the container" rule.
      "-e",
      "HOME=/tmp",
      "-v",
      absolute_project_dir <> ":/workspace",
      "-w",
      "/workspace",
      sandbox_image,
      "sh",
      "-c",
      "gleam deps download && gleam export erlang-shipment",
    ])

  case
    shell.run(
      command: "docker",
      args: docker_args,
      cwd: None,
      env: [],
      timeout_ms: Some(timeout_ms),
    )
  {
    Ok(shell.CommandResult(0, log)) ->
      Ok(SandboxOutcome(absolute_project_dir <> "/build/erlang-shipment", log))
    Ok(shell.CommandResult(code, log)) -> Error(BuildFailed(code, log))
    Error(shell.ExecutableNotFound(_)) -> Error(DockerNotFound)
    Error(shell.TimedOut(partial_log)) -> Error(TimedOut(partial_log))
  }
}

/// `["--user", "<uid>:<gid>"]` for the host's own real uid/gid, or `[]`
/// if that can't be determined (e.g. `id` isn't on PATH) - falling
/// back to running the container as its own default user rather than
/// failing the whole build over a diagnostic-only lookup.
fn user_args() -> List(String) {
  case run_id("-u"), run_id("-g") {
    Ok(uid), Ok(gid) -> ["--user", uid <> ":" <> gid]
    _, _ -> []
  }
}

/// The sandbox image's real, current content identity (`docker image
/// inspect`'s own `.Id`, a `sha256:...` digest of the image as it
/// actually exists locally right now) - what `sandbox_image`'s own doc
/// comment explains that constant *isn't*. `Error(Nil)` if the image
/// hasn't been built yet or `docker`/`id` itself is unavailable;
/// callers needing this for cache-key correctness (see
/// `build/hex_cache.gleam`) should treat that as "don't trust any
/// cache," not as a reason to fail the build outright - a build can
/// still proceed without ever touching the cache.
pub fn image_id() -> Result(String, Nil) {
  case
    shell.run(
      command: "docker",
      args: ["image", "inspect", sandbox_image, "--format", "{{.Id}}"],
      cwd: None,
      env: [],
      timeout_ms: Some(10_000),
    )
  {
    Ok(shell.CommandResult(0, output)) -> Ok(string.trim(output))
    _ -> Error(Nil)
  }
}

fn run_id(flag: String) -> Result(String, Nil) {
  case
    shell.run(
      command: "id",
      args: [flag],
      cwd: None,
      env: [],
      timeout_ms: Some(5000),
    )
  {
    Ok(shell.CommandResult(0, output)) -> Ok(string.trim(output))
    _ -> Error(Nil)
  }
}
