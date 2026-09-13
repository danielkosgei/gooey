//// Runs the real, pinned `gleam build` (gleam 1.18.1 - the exact
//// version `build-sandbox/Dockerfile` pins by digest, and what CI
//// installs via `erlef/setup-beam`) against tiny fixture projects
//// generated on disk, one per category this task's own brief calls
//// out (type error, missing import, syntax error), plus a clean build
//// and a warnings-only build. `compile_diagnostics_test.gleam`
//// exercises the same shapes against *captured* text for fast, exact-
//// match assertions; this file is its companion, meant to fail loudly
//// if a future gleam upgrade silently changes the real output format
//// in a way captured-text tests wouldn't catch (this task's own
//// brief's explicit worry about the compiler's output not being a
//// stable API). Deliberately invokes the host's own `gleam` directly
//// rather than the Docker sandbox: these are fixtures this test
//// itself writes, not untrusted user code, so sandboxing buys nothing
//// here and would only slow the test down - the host's `gleam` is the
//// same pinned version the sandbox image bakes in (verified directly
//// when that image was built - see `build-sandbox/Dockerfile`'s own
//// comment), so it's a faithful stand-in.

import control_plane/build/compile_diagnostics.{
  Clean, CompileFailed, Located, Unlocated,
}
import control_plane/build/shell
import gleam/list
import gleam/option.{Some}
import simplifile
import youid/uuid

pub fn a_real_type_error_parses_to_a_located_diagnostic_test() {
  use dir <- with_fixture(
    "type_error",
    "pub fn main() {\n  let x: Int = \"not an int\"\n  x\n}\n",
  )
  let #(exit_code, output) = run_gleam_build(dir)
  let assert CompileFailed([diagnostic]) =
    compile_diagnostics.diagnose(exit_code, output)
  let assert Located(title: "Type mismatch", line: 2, column: 16, ..) =
    diagnostic
}

pub fn a_real_missing_import_parses_to_located_diagnostics_test() {
  use dir <- with_fixture(
    "missing_import",
    "import this/module/does_not_exist\n\npub fn main() {\n  does_not_exist.thing()\n}\n",
  )
  let #(exit_code, output) = run_gleam_build(dir)
  let assert CompileFailed(diagnostics) =
    compile_diagnostics.diagnose(exit_code, output)
  assert list.length(diagnostics) == 2
  let assert [
    Located(title: "Unknown module", ..),
    Located(title: "Unknown module", ..),
  ] = diagnostics
}

pub fn a_real_syntax_error_parses_with_the_message_on_the_caret_line_test() {
  use dir <- with_fixture("syntax_error", "pub fn main() {\n  let x =\n}\n")
  let #(exit_code, output) = run_gleam_build(dir)
  let assert CompileFailed([diagnostic]) =
    compile_diagnostics.diagnose(exit_code, output)
  let assert Located(title: "Syntax error", message:, ..) = diagnostic
  assert message != ""
}

pub fn a_real_clean_build_produces_no_diagnostics_test() {
  use dir <- with_fixture("clean_fixture", "pub fn main() {\n  1 + 1\n}\n")
  let #(exit_code, output) = run_gleam_build(dir)
  assert compile_diagnostics.diagnose(exit_code, output) == Clean([])
}

pub fn a_real_warning_never_becomes_a_compile_failure_test() {
  use dir <- with_fixture(
    "warn_fixture",
    "pub fn main() {\n  let unused = 5\n  1 + 1\n}\n",
  )
  let #(exit_code, output) = run_gleam_build(dir)
  let assert Clean([Located(title: "Unused variable", ..)]) =
    compile_diagnostics.diagnose(exit_code, output)
}

pub fn a_real_broken_toml_is_unlocated_not_dropped_test() {
  let dir = "/tmp/gooey-compile-diag-real-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir <> "/src")
  let assert Ok(Nil) =
    simplifile.write(dir <> "/gleam.toml", "this is not valid toml [[[\n")
  let assert Ok(Nil) =
    simplifile.write(
      dir <> "/src/broken_toml_fixture.gleam",
      "pub fn main() { 1 }\n",
    )

  let #(exit_code, output) = run_gleam_build(dir)
  let assert Ok(Nil) = simplifile.delete(dir)

  let assert CompileFailed([Unlocated(..)]) =
    compile_diagnostics.diagnose(exit_code, output)
}

fn run_gleam_build(dir: String) -> #(Int, String) {
  let assert Ok(result) =
    shell.run(
      command: "gleam",
      args: ["build"],
      cwd: Some(dir),
      env: [],
      timeout_ms: Some(30_000),
    )
  #(result.exit_code, result.output)
}

fn with_fixture(name: String, source: String, run: fn(String) -> a) -> a {
  let dir = "/tmp/gooey-compile-diag-real-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir <> "/src")
  let assert Ok(Nil) =
    simplifile.write(
      dir <> "/gleam.toml",
      "name = \"" <> name <> "\"\nversion = \"1.0.0\"\n",
    )
  let assert Ok(Nil) =
    simplifile.write(dir <> "/src/" <> name <> ".gleam", source)
  let result = run(dir)
  let assert Ok(Nil) = simplifile.delete(dir)
  result
}
