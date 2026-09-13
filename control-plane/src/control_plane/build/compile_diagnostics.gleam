//// Turns gleam compiler output (`build/sandbox.gleam`'s captured `log`,
//// produced by `gleam deps download && gleam export erlang-shipment`
//// inside the build sandbox) into a structured list of `Diagnostic`s -
//// `{file, line, column, title, message, severity}` - instead of the
//// raw text dump `build/orchestrate.gleam` used to just upload
//// unparsed. A CLI or web UI can then render "file:line:col — title"
//// directly, the way a linter or `tsc` would, rather than a wall of
//// text.
////
//// Step 0 of this task's own brief was to check for a structured
//// output mode before writing a text parser - checked directly against
//// the exact pinned compiler (`gleam --help` / `gleam build --help` /
//// `gleam export --help` against gleam 1.18.1, the version
//// `build-sandbox/Dockerfile` pins by digest): neither `build` nor
//// `export` has a `--json` or similar machine-readable flag. Only
//// `gleam lsp` speaks structured JSON-RPC diagnostics, and that's a
//// persistent editor protocol (initialize, open a document, wait for a
//// `textDocument/publishDiagnostics` notification, shut down) - not
//// worth driving for a one-shot sandboxed build when the human-
//// readable output turns out to be simple and consistent enough to
//// parse directly. Hence this module, parsing text - which the rest of
//// this doc comment, and the fixture tests, treat as exactly the
//// unstable, version-pinned contract the task brief warned it would
//// be: a future `gleam` upgrade can silently change this format, which
//// is why the fixture tests assert exact structured output and are
//// meant to fail loudly (not degrade silently to unparsed text with no
//// signal) if that ever happens.
////
//// Empirically verified against gleam 1.18.1 (`gleam build` and
//// `gleam export erlang-shipment`, both the actual commands the
//// sandbox runs - see `build/sandbox.gleam`), across every category
//// this task calls out plus a couple of edge cases, not assumed:
////
////   - Diagnostics (errors *and* warnings) are always written to
////     stderr, never stdout - stdout is reserved for a final success
////     banner ("Your Erlang shipment has been generated to ...") that
////     only appears on a clean exit. This is why this module parses
////     whatever combined text a caller already has (`shell.gleam`
////     deliberately merges stdout+stderr in terminal order - see that
////     module's own doc comment) rather than requiring a breaking,
////     invasive change to split streams through the shared shell-
////     invocation FFI used by every other caller of `shell.run`: for
////     gleam specifically, no diagnostic information is lost by the
////     merge, because stdout never carries any.
////   - A type error's explanatory message is a separate paragraph
////     below the caret line; a syntax error's message is appended
////     directly after the caret on the *same* line. These are
////     genuinely different shapes (confirmed against real compiler
////     output, not assumed) - exactly why `parse` is a line-by-line
////     scanner and not one regex trying to match both at once.
////   - Diagnostics without a source location exist and are a normal,
////     well-formed part of gleam's own output, not a parser failure:
////     a broken `gleam.toml`, a missing/unresolvable Hex dependency,
////     an Erlang module name collision. These become `Unlocated`
////     rather than being forced into `Located`'s `file`/`line`/
////     `column` fields.
////   - `line`/`column` in a location line (`┌─ path:line:col`) are
////     gleam's own already-computed values, and are codepoint-based,
////     not byte-based (confirmed with a multi-byte-UTF-8 fixture: a
////     column reported past a 3-codepoint/9-byte string matched the
////     codepoint count, not the byte count). This module never
////     recomputes a column via caret-position counting itself, so the
////     byte-vs-codepoint caret math this task's brief warns about
////     doesn't arise here - gleam already did that work correctly.

import control_plane/build/sandbox
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

// `Err`/`Warn`, not `Error`/`Warning` - a same-named, zero-argument
// local constructor would shadow the prelude's own single-argument
// `Result` constructor `Error` for every unqualified use in this
// module (found the hard way: `gleam build` rejected every `Error(_)`
// `Result` pattern in this file as an arity mismatch once `Severity`
// had an `Error` variant of its own).
pub type Severity {
  Err
  Warn
}

pub type Diagnostic {
  /// A diagnostic gleam pinned to a specific place in source - the
  /// normal case for type errors, syntax errors, unknown
  /// imports/references, unused-variable warnings, and so on. `file`
  /// is exactly the path gleam printed, absolute paths included -
  /// gleam prints the same shape for a project's own `src/` files and
  /// for a Hex dependency's source under `build/packages/<pkg>/src/`,
  /// so a caller that wants to label dependency errors differently
  /// (see this task's own brief) should check whether `file` falls
  /// under the project's own `src/`, not assume everything here is
  /// the user's own code.
  Located(
    severity: Severity,
    title: String,
    file: String,
    line: Int,
    column: Int,
    message: String,
  )
  /// A diagnostic gleam emitted without a source location - still a
  /// real, well-formed diagnostic (it has its own `title`), just one
  /// that doesn't point at a specific line: a broken `gleam.toml`, a
  /// missing Hex dependency, an Erlang module name collision. Also
  /// gleam's own fallback destination for a title+message block whose
  /// body this parser doesn't otherwise recognise - see this module's
  /// own doc comment on `ToolingFailure` for the *other*, more severe
  /// fallback (no recognisable diagnostic shape anywhere in the
  /// output at all).
  Unlocated(severity: Severity, title: String, message: String)
}

/// The result of examining one build's exit code *together with* its
/// output - `parse` alone can't distinguish a genuinely clean build
/// from a compiler crash that produced no recognisable diagnostic
/// blocks (both yield an empty `List(Diagnostic)`), so `diagnose` is
/// the entry point real callers (`build/orchestrate.gleam`) should
/// use.
pub type BuildOutcome {
  /// Exit code 0. `diagnostics` may still be non-empty - a clean exit
  /// with warnings.
  Clean(diagnostics: List(Diagnostic))
  /// Exit code non-zero, and at least one diagnostic block was found -
  /// the expected shape of an everyday user compile error.
  CompileFailed(diagnostics: List(Diagnostic))
  /// Exit code non-zero, but *no* diagnostic block was found anywhere
  /// in the output: not a compile error at all, but a compiler
  /// crash/panic/OOM/timeout/unexpected-output-shape. Forcing this
  /// through the diagnostic parser would either silently produce an
  /// empty (misleadingly "clean") list or fabricate a diagnostic that
  /// doesn't exist - this task's own brief calls this out explicitly
  /// ("compiler crashes/timeouts aren't compile errors"), so it's its
  /// own case instead, carrying the raw output as the only honest
  /// thing to show.
  ToolingFailure(raw_output: String)
}

/// Classifies one build's outcome from its exit code and captured
/// output (stdout+stderr combined - see this module's own doc comment
/// on why that merge loses nothing for gleam specifically).
pub fn diagnose(exit_code: Int, output: String) -> BuildOutcome {
  let diagnostics = parse(output)
  case exit_code, diagnostics {
    0, ds -> Clean(ds)
    _, [] -> ToolingFailure(output)
    _, ds -> CompileFailed(ds)
  }
}

/// Convenience wrapper over `diagnose` for the shape
/// `build/sandbox.gleam` and `build/hex_cache.gleam` already return a
/// failed sandboxed build in - a real exit code paired with the
/// compiler's own output for `SandboxError.BuildFailed`, or no
/// compiler output at all (a timeout, or `docker` missing) for the
/// other two variants, which are `ToolingFailure` by construction:
/// there was no compiler run to have emitted diagnostics from.
pub fn diagnose_sandbox_error(error: sandbox.SandboxError) -> BuildOutcome {
  case error {
    sandbox.BuildFailed(exit_code, log) -> diagnose(exit_code, log)
    sandbox.TimedOut(partial_log) -> ToolingFailure(partial_log)
    sandbox.DockerNotFound -> ToolingFailure("docker is not available")
  }
}

/// Splits gleam's combined build output into diagnostic blocks. A
/// line-scanner, not a single regex (see this module's own doc
/// comment on why: type-error and syntax-error messages aren't the
/// same shape) - scans block by block: a `error:`/`warning:` title
/// line starts a block, an optional `┌─ path:line:col` location line
/// (plus its gutter/source/caret lines) follows, then whatever
/// message text remains until the next title line or the end of
/// output. A block whose body doesn't match the expected
/// gutter/source/caret shape at all still keeps its title and
/// whatever text follows as `Unlocated`'s `message` - nothing is
/// dropped, per this task's own brief on always having a fallback.
pub fn parse(output: String) -> List(Diagnostic) {
  output
  |> string.split("\n")
  |> scan([])
  |> list.reverse
}

/// Renders diagnostics as JSON - the shape `build/orchestrate.gleam`
/// uploads alongside the raw log, and what a future web UI's
/// build/deploy API response is meant to serve directly (see this
/// task's own brief on locking the schema down early so the CLI and
/// web UI tasks don't each invent their own). `file`/`line`/`column`
/// are `null` for an `Unlocated` diagnostic - one uniform object shape
/// either way, so a consumer doesn't need to know about this module's
/// `Located`/`Unlocated` distinction, just check whether `file` is
/// `null`.
pub fn outcome_to_json(outcome: BuildOutcome) -> Json {
  case outcome {
    Clean(diagnostics) ->
      json.object([
        #("status", json.string("clean")),
        #("diagnostics", diagnostics_to_json(diagnostics)),
      ])
    CompileFailed(diagnostics) ->
      json.object([
        #("status", json.string("compile_failed")),
        #("diagnostics", diagnostics_to_json(diagnostics)),
      ])
    ToolingFailure(raw_output) ->
      json.object([
        #("status", json.string("tooling_failure")),
        #("diagnostics", json.array([], fn(_) { json.null() })),
        #("raw_output", json.string(raw_output)),
      ])
  }
}

pub fn diagnostics_to_json(diagnostics: List(Diagnostic)) -> Json {
  json.array(diagnostics, diagnostic_to_json)
}

fn diagnostic_to_json(diagnostic: Diagnostic) -> Json {
  case diagnostic {
    Located(severity, title, file, line, column, message) ->
      json.object([
        #("severity", severity_to_json(severity)),
        #("title", json.string(title)),
        #("file", json.string(file)),
        #("line", json.int(line)),
        #("column", json.int(column)),
        #("message", json.string(message)),
      ])
    Unlocated(severity, title, message) ->
      json.object([
        #("severity", severity_to_json(severity)),
        #("title", json.string(title)),
        #("file", json.null()),
        #("line", json.null()),
        #("column", json.null()),
        #("message", json.string(message)),
      ])
  }
}

fn severity_to_json(severity: Severity) -> Json {
  case severity {
    Err -> json.string("error")
    Warn -> json.string("warning")
  }
}

const ansi_red = "\u{001b}[31m"

const ansi_yellow = "\u{001b}[33m"

const ansi_green = "\u{001b}[32m"

const ansi_bold = "\u{001b}[1m"

const ansi_reset = "\u{001b}[0m"

/// Renders a build outcome the way a CLI should show it: colored
/// severity, a precise `file:line:col` under each located diagnostic,
/// and the message indented underneath - "linter output", not "cat
/// the log file" (this task's own brief's framing). A future `cli/`
/// (currently just a placeholder - see that crate's own `main.rs`)
/// consuming this module's `outcome_to_json` over the control-plane's
/// API can reproduce this same rendering itself; this function exists
/// so a Gleam-side caller (or this module's own tests) doesn't have to
/// reinvent it.
pub fn outcome_to_pretty_string(outcome: BuildOutcome) -> String {
  case outcome {
    Clean([]) -> ansi_green <> "Build succeeded, no warnings." <> ansi_reset
    Clean(diagnostics) -> diagnostics_to_pretty_string(diagnostics)
    CompileFailed(diagnostics) -> diagnostics_to_pretty_string(diagnostics)
    ToolingFailure(raw_output) ->
      ansi_red
      <> ansi_bold
      <> "Build tooling failure (not a compile error):"
      <> ansi_reset
      <> "\n"
      <> raw_output
  }
}

fn diagnostics_to_pretty_string(diagnostics: List(Diagnostic)) -> String {
  diagnostics
  |> list.map(diagnostic_to_pretty_string)
  |> string.join("\n\n")
}

fn diagnostic_to_pretty_string(diagnostic: Diagnostic) -> String {
  case diagnostic {
    Located(severity, title, file, line, column, message) -> {
      let #(color, label) = severity_style(severity)
      color
      <> ansi_bold
      <> label
      <> ": "
      <> title
      <> ansi_reset
      <> "\n  "
      <> file
      <> ":"
      <> int.to_string(line)
      <> ":"
      <> int.to_string(column)
      <> case message {
        "" -> ""
        _ -> "\n" <> indent(message)
      }
    }
    Unlocated(severity, title, message) -> {
      let #(color, label) = severity_style(severity)
      color
      <> ansi_bold
      <> label
      <> ": "
      <> title
      <> ansi_reset
      <> case message {
        "" -> ""
        _ -> "\n" <> indent(message)
      }
    }
  }
}

fn severity_style(severity: Severity) -> #(String, String) {
  case severity {
    Err -> #(ansi_red, "error")
    Warn -> #(ansi_yellow, "warning")
  }
}

fn indent(text: String) -> String {
  text
  |> string.split("\n")
  |> list.map(fn(line) { "  " <> line })
  |> string.join("\n")
}

// -- parsing --------------------------------------------------------------

fn scan(lines: List(String), acc: List(Diagnostic)) -> List(Diagnostic) {
  case lines {
    [] -> acc
    [line, ..rest] ->
      case match_title(line) {
        Some(#(severity, title)) -> {
          let #(diagnostic, remaining) = parse_block(severity, title, rest)
          scan(remaining, [diagnostic, ..acc])
        }
        None -> scan(rest, acc)
      }
  }
}

/// A block's title line is always exactly `error: <title>` or
/// `warning: <title>`, no leading indentation - confirmed across every
/// sample this module was built against, both single- and multi-
/// diagnostic runs.
fn match_title(line: String) -> Option(#(Severity, String)) {
  case string.starts_with(line, "error: ") {
    True -> Some(#(Err, string.drop_start(line, 7)))
    False ->
      case string.starts_with(line, "warning: ") {
        True -> Some(#(Warn, string.drop_start(line, 9)))
        False -> None
      }
  }
}

fn parse_block(
  severity: Severity,
  title: String,
  lines: List(String),
) -> #(Diagnostic, List(String)) {
  case lines {
    [] -> #(Unlocated(severity, title, ""), [])
    [maybe_location, ..rest] ->
      case match_location(maybe_location) {
        Some(#(file, line_no, column)) -> {
          let after_reference = skip_gutter_and_source(rest)
          let #(caret_trailing, after_caret) =
            consume_caret_line(after_reference)
          let seed = case caret_trailing {
            Some("") | None -> []
            Some(text) -> [text]
          }
          let #(message_lines, remaining) = collect_message(after_caret, seed)
          let message = message_lines |> string.join("\n") |> string.trim
          #(Located(severity, title, file, line_no, column, message), remaining)
        }
        None -> {
          let #(message_lines, remaining) = collect_message(lines, [])
          let message = message_lines |> string.join("\n") |> string.trim
          #(Unlocated(severity, title, message), remaining)
        }
      }
  }
}

/// Matches `  ┌─ path:line:col` (arbitrary leading whitespace, then
/// gleam's own box-drawing marker). Splits the trailing `path:line:col`
/// from the *right* (last two `:`-separated segments are line and
/// column) rather than the left, so a path that itself happens to
/// contain a colon - not expected on the sandbox's own Linux
/// filesystem, but not assumed either - still resolves correctly.
fn match_location(line: String) -> Option(#(String, Int, Int)) {
  let trimmed = string.trim_start(line)
  case string.starts_with(trimmed, "┌─ ") {
    False -> None
    True -> {
      let rest = string.drop_start(trimmed, 3)
      let parts = string.split(rest, ":")
      case list.length(parts) >= 3 {
        False -> None
        True -> {
          let assert Ok(column_str) = list.last(parts)
          let without_column = list.take(parts, list.length(parts) - 1)
          let assert Ok(line_str) = list.last(without_column)
          let file_parts =
            list.take(without_column, list.length(without_column) - 1)
          case int.parse(line_str), int.parse(column_str) {
            Ok(line_no), Ok(column) ->
              Some(#(string.join(file_parts, ":"), line_no, column))
            _, _ -> None
          }
        }
      }
    }
  }
}

/// Consumes the blank gutter line (`  │`) immediately after a location
/// line, then every consecutive numbered source line (`<digits> │
/// ...`) after it - defensively more than one, in case a future
/// multi-line span renders several, though every sample this module
/// was built against only ever showed one. Leaves `lines` untouched if
/// the expected shape isn't there at all, so whatever comes next just
/// ends up folded into the diagnostic's message instead of being lost
/// (this task's own brief's fallback requirement).
fn skip_gutter_and_source(lines: List(String)) -> List(String) {
  case lines {
    [line, ..rest] ->
      case string.trim(line) == "│" {
        True -> skip_source_lines(rest)
        False -> lines
      }
    [] -> []
  }
}

fn skip_source_lines(lines: List(String)) -> List(String) {
  case lines {
    [line, ..rest] ->
      case is_source_line(line) {
        True -> skip_source_lines(rest)
        False -> lines
      }
    [] -> []
  }
}

/// `<digits> │ ...` - the line-numbered source line under a location.
fn is_source_line(line: String) -> Bool {
  case string.split_once(line, "│") {
    Ok(#(before, _after)) -> is_digits(string.trim(before))
    Error(Nil) -> False
  }
}

fn is_digits(text: String) -> Bool {
  case text {
    "" -> False
    _ ->
      text
      |> string.to_graphemes
      |> list.all(fn(grapheme) {
        case grapheme {
          "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" -> True
          _ -> False
        }
      })
  }
}

/// Matches the caret line (`  │      ^^^^ trailing text`) - no line
/// number before the `│`, then a run of one or more `^` after it.
/// Returns whatever text follows the carets on that same line (may be
/// empty) - a syntax error's explanation is appended right there
/// rather than in a separate paragraph below (see this module's own
/// doc comment on why that's a genuinely different shape from a type
/// error's).
fn consume_caret_line(lines: List(String)) -> #(Option(String), List(String)) {
  case lines {
    [line, ..rest] ->
      case match_caret(line) {
        Some(trailing) -> #(Some(trailing), rest)
        None -> #(None, lines)
      }
    [] -> #(None, [])
  }
}

fn match_caret(line: String) -> Option(String) {
  case string.split_once(line, "│") {
    Error(Nil) -> None
    Ok(#(before, after)) ->
      case string.trim(before) {
        "" -> {
          let trimmed_after = string.trim_start(after)
          case string.starts_with(trimmed_after, "^") {
            True -> Some(string.trim_start(drop_leading_carets(trimmed_after)))
            False -> None
          }
        }
        _ -> None
      }
  }
}

fn drop_leading_carets(text: String) -> String {
  case string.starts_with(text, "^") {
    True -> drop_leading_carets(string.drop_start(text, 1))
    False -> text
  }
}

/// Collects a diagnostic's remaining message text: every line,
/// including internal blank lines (paragraph breaks - a type error's
/// "Expected type: ... Found type: ..." is multiple paragraphs), until
/// either the output ends or a blank line is immediately followed by
/// the next `error:`/`warning:` title *or* one of gleam's own progress
/// lines (`  Compiling x`, `   Compiled in 0.28s`, ...) - both are
/// block separators, consumed but not included in the message, and
/// `lines` starting at that next line is returned unconsumed (`scan`
/// harmlessly skips a progress line itself; it only acts on titles).
/// Found the progress-line case the hard way: a warnings-only build's
/// trailing `   Compiled in 0.28s` line was otherwise getting folded
/// into the last warning's own message text, which is wrong - that
/// line belongs to gleam's own CLI progress reporting, not to any
/// diagnostic.
fn collect_message(
  lines: List(String),
  seed: List(String),
) -> #(List(String), List(String)) {
  collect_message_loop(lines, list.reverse(seed))
}

fn collect_message_loop(
  lines: List(String),
  acc_rev: List(String),
) -> #(List(String), List(String)) {
  case lines {
    [] -> #(list.reverse(acc_rev), [])
    [line, ..rest] ->
      case string.trim(line) == "" {
        False -> collect_message_loop(rest, [line, ..acc_rev])
        True ->
          case rest {
            [next, ..] ->
              case is_block_boundary(next) {
                True -> #(list.reverse(acc_rev), rest)
                False -> collect_message_loop(rest, [line, ..acc_rev])
              }
            [] -> #(list.reverse(acc_rev), [])
          }
      }
  }
}

fn is_block_boundary(line: String) -> Bool {
  case match_title(line) {
    Some(_) -> True
    None -> is_progress_line(line)
  }
}

/// gleam's own CLI progress reporting (`  Resolving versions`,
/// `  Compiling <pkg>`, `   Compiled in <n>s`, `   Exported <pkg>`,
/// `  Downloading packages`, ...) - never a diagnostic's own message
/// text, so a diagnostic's message never legitimately starts with one
/// of these exact phrases.
fn is_progress_line(line: String) -> Bool {
  let trimmed = string.trim_start(line)
  string.starts_with(trimmed, "Resolving versions")
  || string.starts_with(trimmed, "Compiling ")
  || string.starts_with(trimmed, "Compiled in ")
  || string.starts_with(trimmed, "Exported ")
  || string.starts_with(trimmed, "Downloading packages")
  || string.starts_with(trimmed, "Packages downloaded")
}
