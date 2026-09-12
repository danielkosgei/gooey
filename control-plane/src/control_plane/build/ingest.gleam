//// Safely extracts a pushed Gleam project (a plain, uncompressed POSIX tar
//// byte stream - see the module doc below for why) into a work directory
//// this process controls.
////
//// ## Input contract
////
//// This accepts a *plain tar* `BitArray` - not gzipped, not any other
//// wrapper. `git archive --format=tar` produces exactly this, which is a
//// natural fit for "a pushed Gleam project" and needs no compression
//// library on either side. If a transport wants to gzip it over the wire
//// (e.g. HTTP `Content-Encoding: gzip`), that's the transport's concern to
//// undo before calling `extract` - not this module's. There's no
//// "receive a push over the wire" task yet (see docs/data-model.md and the
//// control-plane task list), so this module's own boundary is deliberately
//// "given tar bytes, however they arrived" rather than reaching further
//// up into a transport that doesn't exist.
////
//// ## Why extraction is guarded at all
////
//// The input is fully attacker-controlled (a user's pushed project). Two
//// real vulnerability classes apply directly:
////
//// - **Zip-slip / path traversal**: an entry named e.g.
////   `../../../etc/passwd` or `/etc/passwd` would, if extracted naively,
////   write outside the intended work directory. `validate_entries` checks
////   every entry's name *before* anything is extracted - the archive is
////   listed first (`tar_ffi.list_entries`, which parses the tar structure
////   without touching the filesystem) and rejected outright if any entry
////   looks unsafe, rather than extracting some files before discovering a
////   bad one.
//// - **Resource exhaustion**: a huge or deeply-nested archive extracted
////   blindly can fill a disk or exhaust inodes. `validate_entries` enforces
////   file-count, total-size, and path-depth limits against the *listed*
////   metadata, again before any bytes are written.
////
//// Symlink (and anything that isn't a plain file or directory - hard
//// links, device files, FIFOs, ...) entries are rejected outright, not
//// followed or reinterpreted: this module has no legitimate use for them
//// in a source project, and a symlink is itself a path-traversal vector
//// (a link that resolves outside the work directory, planted by the
//// archive itself).

import control_plane/build/tar_ffi.{
  type EntryType, Directory, Other, Regular, Symlink,
}
import gleam/int
import gleam/list
import gleam/string

pub type IngestError {
  /// `name` is the exact entry name from the archive; `reason` is a short
  /// human-readable description of what's wrong with it (not a variant per
  /// reason - the specific wording isn't something callers are expected to
  /// pattern-match on, unlike the other variants here).
  UnsafeEntry(name: String, reason: String)
  TooManyFiles(limit: Int, actual: Int)
  TooLarge(limit_bytes: Int, actual_bytes: Int)
  /// The archive isn't a valid tar stream at all, or `erl_tar` otherwise
  /// couldn't list/extract it.
  CorruptArchive(reason: String)
}

/// Hard limits on what this will extract, checked against the archive's
/// own listing before any file is written. A Gleam source project is
/// source code and a handful of small manifests - these are generous for
/// that, not for arbitrary uploads.
pub const max_files = 5000

pub const max_total_bytes = 100_000_000

pub const max_path_depth = 32

/// Lists the archive's entries and extracts them into `work_dir` if (and
/// only if) every entry passes `validate_entries` - `work_dir` is expected
/// to already exist and be empty; this doesn't create or clean it, so a
/// caller scoping one temp directory per build ID (per the ingestion
/// boundary this module assumes) stays in full control of that lifecycle.
pub fn extract(
  archive: BitArray,
  work_dir: String,
) -> Result(Nil, List(IngestError)) {
  case tar_ffi.list_entries(archive) {
    Error(reason) -> Error([CorruptArchive(reason)])
    Ok(entries) -> {
      case validate_entries(entries) {
        Error(errors) -> Error(errors)
        Ok(Nil) ->
          case tar_ffi.extract(archive, work_dir) {
            Ok(Nil) -> Ok(Nil)
            Error(reason) -> Error([CorruptArchive(reason)])
          }
      }
    }
  }
}

/// The safety/resource checks, pulled out as a pure function (no FFI, no
/// filesystem) specifically so they're directly unit-testable against
/// hand-built entry lists - including shapes (symlinks especially) that
/// aren't practical to construct as real tar bytes in a test. Collects
/// every problem found rather than stopping at the first, since a caller
/// surfacing this to whoever pushed the project can report everything
/// wrong at once instead of a fix-one-resubmit-find-the-next loop.
pub fn validate_entries(
  entries: List(#(String, EntryType, Int)),
) -> Result(Nil, List(IngestError)) {
  let count = list.length(entries)
  let total_bytes =
    list.fold(entries, 0, fn(acc, entry) {
      let #(_, _, size) = entry
      acc + size
    })

  let count_error = case count > max_files {
    True -> [TooManyFiles(max_files, count)]
    False -> []
  }
  let size_error = case total_bytes > max_total_bytes {
    True -> [TooLarge(max_total_bytes, total_bytes)]
    False -> []
  }
  let entry_errors =
    list.filter_map(entries, fn(entry) {
      let #(name, entry_type, _size) = entry
      case validate_entry(name, entry_type) {
        Ok(Nil) -> Error(Nil)
        Error(reason) -> Ok(UnsafeEntry(name, reason))
      }
    })

  let all_errors = list.flatten([count_error, size_error, entry_errors])
  case all_errors {
    [] -> Ok(Nil)
    errors -> Error(errors)
  }
}

fn validate_entry(name: String, entry_type: EntryType) -> Result(Nil, String) {
  case entry_type {
    Symlink -> Error("symlinks are not allowed in a pushed project")
    Other -> Error("only regular files and directories are allowed")
    Regular | Directory -> validate_entry_name(name)
  }
}

fn validate_entry_name(name: String) -> Result(Nil, String) {
  case name {
    "" -> Error("empty entry name")
    _ -> {
      case string.contains(name, "\u{0}") {
        True -> Error("entry name contains a NUL byte")
        False -> validate_not_absolute(name)
      }
    }
  }
}

fn validate_not_absolute(name: String) -> Result(Nil, String) {
  let is_posix_absolute = string.starts_with(name, "/")
  // Defensive: also reject Windows-style drive-letter/UNC absolute paths
  // even though extraction targets a POSIX filesystem - the archive is
  // attacker-controlled and this costs nothing to check. This does mean
  // an (unusual) entry name with ":" as its second character gets
  // rejected even when it isn't actually a drive letter; that false
  // positive is an acceptable trade for not having to reason about
  // drive-letter parsing edge cases in attacker-controlled input.
  let is_windows_absolute =
    string.starts_with(name, "\\") || string.slice(name, 1, 1) == ":"
  case is_posix_absolute || is_windows_absolute {
    True -> Error("absolute paths are not allowed: " <> name)
    False -> validate_segments(name)
  }
}

fn validate_segments(name: String) -> Result(Nil, String) {
  let segments = string.split(name, "/")
  // A single trailing empty segment just means `name` ended in "/" (the
  // usual way directory entries are named in a tar archive) - not a
  // problem on its own. Only strip *one* trailing empty segment so an
  // actual "//" right before the end is still caught below.
  let segments = case list.reverse(segments) {
    ["", ..rest] -> list.reverse(rest)
    _ -> segments
  }
  case list.length(segments) > max_path_depth {
    True ->
      Error(
        "path is nested too deeply (max "
        <> int.to_string(max_path_depth)
        <> " segments): "
        <> name,
      )
    False ->
      case list.any(segments, fn(segment) { segment == ".." }) {
        True -> Error("path traversal (\"..\") is not allowed: " <> name)
        False ->
          case list.any(segments, fn(segment) { segment == "" }) {
            True -> Error("empty path segment (\"//\"): " <> name)
            False -> Ok(Nil)
          }
      }
  }
}
