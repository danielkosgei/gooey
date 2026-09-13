//// Thin typed wrapper around spawning an external process
//// (`control_plane_build_shell_ffi.erl` does the actual FFI work) -
//// used by build-sandbox orchestration (running `docker`) and
//// artifact storage (running `tar`/`mc`). Spawns the named executable
//// directly via `open_port(spawn_executable, ...)`, not a shell, so
//// there's no shell-injection surface from `args` regardless of what
//// they contain.

import gleam/option.{type Option}

pub type CommandResult {
  CommandResult(exit_code: Int, output: String)
}

pub type CommandError {
  /// `command` isn't on PATH at all - nothing was spawned.
  ExecutableNotFound(command: String)
  /// The process didn't exit within `timeout_ms` and was killed.
  /// `partial_output` is whatever it had produced up to that point -
  /// worth keeping (e.g. as a build log) even though the command never
  /// finished. This is the actual enforcement of "a hostile build
  /// can't hang forever" - see `build/sandbox.gleam`, the one caller
  /// that runs genuinely untrusted code and always sets a timeout.
  TimedOut(partial_output: String)
}

/// Runs `command args...`, waiting for it to exit (or `timeout_ms` to
/// elapse, if given - `None` waits indefinitely, appropriate only for
/// commands this codebase itself controls both the input to and the
/// running time of, e.g. `mc stat`). `output` is stdout and stderr
/// combined, in the order the process produced them - the same
/// interleaving a terminal would show, which is what build/upload
/// logs are for (see `build/orchestrate.gleam`). A non-zero
/// `exit_code` is not itself an `Error` here - the caller decides what
/// exit codes mean for the specific command it ran.
pub fn run(
  command command: String,
  args args: List(String),
  cwd cwd: Option(String),
  env env: List(#(String, String)),
  timeout_ms timeout_ms: Option(Int),
) -> Result(CommandResult, CommandError) {
  case ffi_run(command, args, cwd, env, timeout_ms) {
    Ok(#(exit_code, output)) -> Ok(CommandResult(exit_code, output))
    Error(#("timeout", partial_output)) -> Error(TimedOut(partial_output))
    Error(#(_, _)) -> Error(ExecutableNotFound(command))
  }
}

@external(erlang, "control_plane_build_shell_ffi", "run")
fn ffi_run(
  command: String,
  args: List(String),
  cwd: Option(String),
  env: List(#(String, String)),
  timeout_ms: Option(Int),
) -> Result(#(Int, String), #(String, String))
