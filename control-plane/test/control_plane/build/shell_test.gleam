import control_plane/build/shell
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import simplifile
import youid/uuid

pub fn run_captures_stdout_and_success_exit_code_test() {
  let assert Ok(result) =
    shell.run(
      command: "git",
      args: ["--version"],
      cwd: None,
      env: [],
      timeout_ms: None,
    )

  result.exit_code |> should.equal(0)
  result.output |> string.contains("git version") |> should.be_true
}

pub fn run_reports_nonzero_exit_code_test() {
  let assert Ok(result) =
    shell.run(
      command: "git",
      args: ["definitely-not-a-real-subcommand"],
      cwd: None,
      env: [],
      timeout_ms: None,
    )

  should.be_true(result.exit_code != 0)
}

pub fn run_reports_executable_not_found_test() {
  let result =
    shell.run(
      command: "definitely-does-not-exist-binary-xyz",
      args: [],
      cwd: None,
      env: [],
      timeout_ms: None,
    )

  should.equal(
    result,
    Error(shell.ExecutableNotFound("definitely-does-not-exist-binary-xyz")),
  )
}

pub fn run_kills_and_times_out_a_long_running_process_test() {
  // A generously long sleep, cut short by a much shorter timeout - this
  // is the actual enforcement mechanism a hostile build sandbox relies
  // on (see build/sandbox.gleam), so it's worth verifying for real
  // rather than trusting the FFI's own doc comment.
  let result =
    shell.run(
      command: "sleep",
      args: ["30"],
      cwd: None,
      env: [],
      timeout_ms: Some(200),
    )

  case result {
    Error(shell.TimedOut(_)) -> Nil
    other -> panic as { "expected TimedOut, got " <> string.inspect(other) }
  }
}

pub fn run_passes_cwd_through_test() {
  // A marker file that exists only inside a fresh temp directory, not
  // this test process's own cwd - `test -f marker` (a relative path)
  // can only succeed if `cwd` actually reached the spawned process,
  // since nothing in this test's real cwd is named that.
  let dir = "tmp-shell-cwd-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) = simplifile.write(dir <> "/marker", "")

  let assert Ok(result) =
    shell.run(
      command: "test",
      args: ["-f", "marker"],
      cwd: Some(dir),
      env: [],
      timeout_ms: None,
    )

  let assert Ok(Nil) = simplifile.delete(dir)

  result.exit_code |> should.equal(0)
}
