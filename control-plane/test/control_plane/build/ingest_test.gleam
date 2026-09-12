import control_plane/build/ingest.{TooLarge, TooManyFiles, UnsafeEntry}
import control_plane/build/tar_ffi.{Directory, Other, Regular, Symlink}
import gleam/int
import gleam/list

pub fn valid_entries_pass_test() {
  let entries = [
    #("gleam.toml", Regular, 120),
    #("src/", Directory, 0),
    #("src/my_app.gleam", Regular, 340),
  ]
  assert ingest.validate_entries(entries) == Ok(Nil)
}

pub fn empty_archive_passes_test() {
  assert ingest.validate_entries([]) == Ok(Nil)
}

pub fn path_traversal_is_rejected_test() {
  let entries = [#("../../etc/passwd", Regular, 10)]
  let assert Error([UnsafeEntry(name, _reason)]) =
    ingest.validate_entries(entries)
  assert name == "../../etc/passwd"
}

pub fn path_traversal_in_the_middle_is_rejected_test() {
  let entries = [#("src/../../etc/passwd", Regular, 10)]
  let assert Error([UnsafeEntry(_, _)]) = ingest.validate_entries(entries)
}

pub fn absolute_posix_path_is_rejected_test() {
  let entries = [#("/etc/passwd", Regular, 10)]
  let assert Error([UnsafeEntry(name, _)]) = ingest.validate_entries(entries)
  assert name == "/etc/passwd"
}

pub fn absolute_windows_path_is_rejected_test() {
  let entries = [#("C:/Windows/System32", Regular, 10)]
  let assert Error([UnsafeEntry(_, _)]) = ingest.validate_entries(entries)
}

pub fn symlink_is_rejected_test() {
  let entries = [#("src/evil_link", Symlink, 0)]
  let assert Error([UnsafeEntry(name, reason)]) =
    ingest.validate_entries(entries)
  assert name == "src/evil_link"
  assert reason == "symlinks are not allowed in a pushed project"
}

pub fn other_entry_types_are_rejected_test() {
  let entries = [#("src/some_fifo", Other, 0)]
  let assert Error([UnsafeEntry(_, _)]) = ingest.validate_entries(entries)
}

pub fn directory_entries_with_a_trailing_slash_are_fine_test() {
  // A tar archive conventionally names directory entries with a trailing
  // "/" (e.g. "src/") - this must not be mistaken for the "//" double-slash
  // (empty path segment) case below.
  let entries = [#("src/", Directory, 0), #("src/nested/", Directory, 0)]
  assert ingest.validate_entries(entries) == Ok(Nil)
}

pub fn double_slash_is_rejected_test() {
  let entries = [#("src//my_app.gleam", Regular, 10)]
  let assert Error([UnsafeEntry(_, _)]) = ingest.validate_entries(entries)
}

pub fn deeply_nested_path_is_rejected_test() {
  let deep_path =
    list.repeat("d", 40)
    |> list.append(["file.gleam"])
    |> list_join_slash
  let entries = [#(deep_path, Regular, 10)]
  let assert Error([UnsafeEntry(_, _)]) = ingest.validate_entries(entries)
}

fn list_join_slash(segments: List(String)) -> String {
  case segments {
    [] -> ""
    [single] -> single
    [first, ..rest] -> first <> "/" <> list_join_slash(rest)
  }
}

pub fn too_many_files_is_rejected_test() {
  // int.range's `to` bound is exclusive (see its own doc example), so
  // `max_files + 2` is what actually produces `max_files + 1` entries.
  let entries =
    int.range(from: 1, to: ingest.max_files + 2, with: [], run: fn(acc, n) {
      [n, ..acc]
    })
    |> list.map(fn(n) { #("file_" <> int.to_string(n) <> ".gleam", Regular, 1) })
  let assert Error(errors) = ingest.validate_entries(entries)
  assert list.any(errors, fn(e) {
    case e {
      TooManyFiles(limit, actual) ->
        limit == ingest.max_files && actual == ingest.max_files + 1
      _ -> False
    }
  })
}

pub fn too_large_is_rejected_test() {
  let entries = [#("huge.gleam", Regular, ingest.max_total_bytes + 1)]
  assert ingest.validate_entries(entries)
    == Error([TooLarge(ingest.max_total_bytes, ingest.max_total_bytes + 1)])
}

pub fn multiple_problems_are_all_collected_test() {
  // Both a bad entry *and* an over-size total should both be reported,
  // not just whichever check happened to run first.
  let entries = [
    #("../escape", Regular, ingest.max_total_bytes + 1),
  ]
  let assert Error(errors) = ingest.validate_entries(entries)
  assert list.length(errors) == 2
  assert list.any(errors, fn(e) {
    case e {
      UnsafeEntry(_, _) -> True
      _ -> False
    }
  })
  assert list.any(errors, fn(e) {
    case e {
      TooLarge(_, _) -> True
      _ -> False
    }
  })
}
