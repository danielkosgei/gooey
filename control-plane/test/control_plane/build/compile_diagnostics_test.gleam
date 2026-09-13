//// Pure, fast tests asserting exact structured output against gleam
//// 1.18.1's real diagnostic text, captured verbatim (see each
//// constant's own comment) rather than hand-written - these are
//// deliberately exact-match assertions, not "contains" checks, so a
//// change to this module's parsing logic that silently loses or
//// reshapes information fails loudly here. `compile_diagnostics_
//// real_compiler_test.gleam` is this file's companion: it runs the
//// actual pinned compiler instead of replaying captured text, so a
//// future gleam upgrade that changes the *real* output format is
//// caught even if this file's captured constants go stale.

import control_plane/build/compile_diagnostics.{
  Clean, CompileFailed, Err, Located, ToolingFailure, Unlocated, Warn,
}
import gleam/json
import gleam/string.{contains}

/// Captured via `gleam build` against a `let x: Int = "not an int"`
/// fixture (gleam 1.18.1).
const type_error_output = "  Resolving versions
  Compiling type_error
error: Type mismatch
  ┌─ /tmp/gleam_err_probe/type_error/src/type_error.gleam:2:16
  │
2 │   let x: Int = \"not an int\"
  │                ^^^^^^^^^^^^

Expected type:

    Int

Found type:

    String

"

pub fn type_mismatch_parses_to_a_located_diagnostic_test() {
  let assert [diagnostic] = compile_diagnostics.parse(type_error_output)
  assert diagnostic
    == Located(
      severity: Err,
      title: "Type mismatch",
      file: "/tmp/gleam_err_probe/type_error/src/type_error.gleam",
      line: 2,
      column: 16,
      message: "Expected type:\n\n    Int\n\nFound type:\n\n    String",
    )
}

pub fn type_mismatch_diagnoses_as_compile_failed_test() {
  let assert CompileFailed([_]) =
    compile_diagnostics.diagnose(1, type_error_output)
}

/// Captured via `gleam build` against `import this/module/does_not_exist`
/// followed by a reference to it (gleam 1.18.1) - two diagnostic
/// blocks from one run, proving multi-error output isn't truncated to
/// the first match.
const missing_import_output = "  Resolving versions
  Compiling missing_import
error: Unknown module
  ┌─ /tmp/gleam_err_probe/missing_import/src/missing_import.gleam:1:1
  │
1 │ import this/module/does_not_exist
  │ ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^

No module has been found with the name `this/module/does_not_exist`.

error: Unknown module
  ┌─ /tmp/gleam_err_probe/missing_import/src/missing_import.gleam:4:3
  │
4 │   does_not_exist.thing()
  │   ^^^^^^^^^^^^^^

No module has been found with the name `does_not_exist`.

"

pub fn missing_import_parses_both_diagnostic_blocks_test() {
  let diagnostics = compile_diagnostics.parse(missing_import_output)
  assert diagnostics
    == [
      Located(
        severity: Err,
        title: "Unknown module",
        file: "/tmp/gleam_err_probe/missing_import/src/missing_import.gleam",
        line: 1,
        column: 1,
        message: "No module has been found with the name `this/module/does_not_exist`.",
      ),
      Located(
        severity: Err,
        title: "Unknown module",
        file: "/tmp/gleam_err_probe/missing_import/src/missing_import.gleam",
        line: 4,
        column: 3,
        message: "No module has been found with the name `does_not_exist`.",
      ),
    ]
}

/// Captured via `gleam build` against `let x =\n}` (a value expected
/// but never given) - a syntax error's explanation is appended
/// directly after the caret on the *same* line, unlike a type error's
/// separate paragraph below it (see this module's own doc comment on
/// why that's a genuinely different shape, not an oversight).
const syntax_error_output = "  Resolving versions
error: Syntax error
  ┌─ /tmp/gleam_err_probe/syntax_error/src/syntax_error.gleam:2:9
  │
2 │   let x =
  │         ^ I was expecting a value after this

"

pub fn syntax_error_message_comes_from_the_caret_line_itself_test() {
  let assert [diagnostic] = compile_diagnostics.parse(syntax_error_output)
  assert diagnostic
    == Located(
      severity: Err,
      title: "Syntax error",
      file: "/tmp/gleam_err_probe/syntax_error/src/syntax_error.gleam",
      line: 2,
      column: 9,
      message: "I was expecting a value after this",
    )
}

/// Captured via `gleam build` against a clean two-line function - no
/// diagnostic blocks anywhere, just gleam's own progress lines.
const clean_output = "  Resolving versions
  Compiling clean
   Compiled in 0.28s
"

pub fn clean_build_produces_no_spurious_diagnostics_test() {
  assert compile_diagnostics.parse(clean_output) == []
}

pub fn clean_build_diagnoses_as_clean_test() {
  assert compile_diagnostics.diagnose(0, clean_output) == Clean([])
}

/// Captured via `gleam build` against an unused `let` binding - exit
/// code 0 despite the warning, which is exactly the case this test
/// guards: a warning must never be miscategorised as a build failure.
const warnings_only_output = "  Resolving versions
  Compiling warnings_only
warning: Unused variable
  ┌─ /tmp/gleam_err_probe/warnings_only/src/warnings_only.gleam:2:7
  │
2 │   let unused = 5
  │       ^^^^^^ This variable is never used

Hint: You can ignore it with an underscore: `_unused`.

   Compiled in 0.28s
"

pub fn warnings_are_not_miscategorised_as_errors_test() {
  let assert [diagnostic] = compile_diagnostics.parse(warnings_only_output)
  assert diagnostic
    == Located(
      severity: Warn,
      title: "Unused variable",
      file: "/tmp/gleam_err_probe/warnings_only/src/warnings_only.gleam",
      line: 2,
      column: 7,
      message: "This variable is never used\n\nHint: You can ignore it with an underscore: `_unused`.",
    )
}

pub fn warnings_only_build_diagnoses_as_clean_with_diagnostics_test() {
  let assert Clean([Located(severity: Warn, ..)]) =
    compile_diagnostics.diagnose(0, warnings_only_output)
}

/// Captured via `gleam build` against a broken `gleam.toml` (invalid
/// TOML syntax) - a real gleam diagnostic with a title and message,
/// but no `┌─ path:line:col` location line at all: this is
/// `Unlocated`, not a parse failure. (The nested `TOML parse error at
/// line 1, column 6` block inside the message is the `toml` crate's
/// *own*, unrelated ASCII-pipe error formatting - not gleam's `┌─`/`│`
/// box-drawing marker, so it correctly doesn't get mistaken for a
/// second, nested location.)
const bad_gleam_toml_output = "error: File IO failure

An error occurred while trying to parse this file:

    /tmp/gleam_err_probe2/bad_toml/gleam.toml

The error message from the file IO library was:

    TOML parse error at line 1, column 6
  |
1 | this is not valid toml [[[
  |      ^
key with no value, expected `=`


"

pub fn broken_gleam_toml_is_an_unlocated_diagnostic_test() {
  let assert [Unlocated(severity: Err, title: "File IO failure", message:)] =
    compile_diagnostics.parse(bad_gleam_toml_output)
  assert message != ""
}

pub fn broken_gleam_toml_diagnoses_as_compile_failed_test() {
  let assert CompileFailed([Unlocated(..)]) =
    compile_diagnostics.diagnose(1, bad_gleam_toml_output)
}

/// A compiler crash/timeout has no `error:`/`warning:` title anywhere
/// - `diagnose` must not report this as a clean, error-free build just
/// because `parse` found nothing to structure.
pub fn output_with_no_diagnostic_blocks_and_a_nonzero_exit_is_a_tooling_failure_test() {
  let raw =
    "panic: an unexpected internal error occurred\n  at some/erlang/module.erl:42"
  assert compile_diagnostics.diagnose(1, raw) == ToolingFailure(raw)
}

pub fn a_timed_out_build_never_silently_reports_zero_errors_test() {
  let assert ToolingFailure(_) =
    compile_diagnostics.diagnose(137, "(build timed out and was killed)")
}

pub fn outcome_to_json_uses_null_location_fields_for_unlocated_diagnostics_test() {
  let outcome =
    CompileFailed([
      Unlocated(
        severity: Err,
        title: "Dependency resolution failed",
        message: "the package was not found",
      ),
    ])
  let rendered = compile_diagnostics.outcome_to_json(outcome) |> json.to_string
  assert rendered
    == "{\"status\":\"compile_failed\",\"diagnostics\":[{\"severity\":\"error\",\"title\":\"Dependency resolution failed\",\"file\":null,\"line\":null,\"column\":null,\"message\":\"the package was not found\"}]}"
}

pub fn outcome_to_json_carries_line_and_column_for_located_diagnostics_test() {
  let outcome =
    CompileFailed([
      Located(
        severity: Err,
        title: "Type mismatch",
        file: "src/app.gleam",
        line: 3,
        column: 7,
        message: "Expected type:\n\n    Int",
      ),
    ])
  let rendered = compile_diagnostics.outcome_to_json(outcome) |> json.to_string
  assert rendered
    == "{\"status\":\"compile_failed\",\"diagnostics\":[{\"severity\":\"error\",\"title\":\"Type mismatch\",\"file\":\"src/app.gleam\",\"line\":3,\"column\":7,\"message\":\"Expected type:\\n\\n    Int\"}]}"
}

pub fn tooling_failure_json_carries_the_raw_output_test() {
  let outcome = ToolingFailure("some crash text")
  let rendered = compile_diagnostics.outcome_to_json(outcome) |> json.to_string
  assert rendered
    == "{\"status\":\"tooling_failure\",\"diagnostics\":[],\"raw_output\":\"some crash text\"}"
}

pub fn pretty_string_includes_file_line_and_column_test() {
  let outcome =
    CompileFailed([
      Located(
        severity: Err,
        title: "Type mismatch",
        file: "src/app.gleam",
        line: 3,
        column: 7,
        message: "Expected Int, found String",
      ),
    ])
  let rendered = compile_diagnostics.outcome_to_pretty_string(outcome)
  assert contains(rendered, "src/app.gleam:3:7")
  assert contains(rendered, "Type mismatch")
  assert contains(rendered, "Expected Int, found String")
}

pub fn pretty_string_of_a_clean_no_warning_build_says_so_test() {
  let rendered = compile_diagnostics.outcome_to_pretty_string(Clean([]))
  assert contains(rendered, "no warnings")
}
