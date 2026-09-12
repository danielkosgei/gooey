//// End-to-end tests for `ingest.extract`, exercising the real FFI path
//// (`control_plane_build_tar_ffi.erl` -> `erl_tar`) against genuine tar
//// bytes built by `test_tar_builder.create` - unlike ingest_test.gleam's
//// tests, which check `validate_entries` directly against hand-built
//// entry lists and never touch a real archive or the filesystem. Both
//// are needed: the pure tests give fast, exhaustive coverage of the
//// safety logic itself, and these prove the FFI wiring to `erl_tar`
//// actually works.

import control_plane/build/ingest.{CorruptArchive, UnsafeEntry}
import control_plane/build/test_tar_builder
import gleam/bit_array
import gleam/list
import simplifile
import youid/uuid

pub fn extracting_a_valid_archive_writes_the_files_test() {
  let assert Ok(archive) =
    test_tar_builder.create([
      #("gleam.toml", bit_array.from_string("name = \"tiny\"\n")),
      #("src/tiny.gleam", bit_array.from_string("pub fn main() { Nil }\n")),
    ])

  use work_dir <- with_temp_dir()
  assert ingest.extract(archive, work_dir) == Ok(Nil)

  let assert Ok(manifest_content) = simplifile.read(work_dir <> "/gleam.toml")
  assert manifest_content == "name = \"tiny\"\n"

  let assert Ok(source_content) = simplifile.read(work_dir <> "/src/tiny.gleam")
  assert source_content == "pub fn main() { Nil }\n"
}

pub fn a_path_traversal_archive_is_rejected_and_nothing_is_written_test() {
  let assert Ok(archive) =
    test_tar_builder.create([
      #("gleam.toml", bit_array.from_string("name = \"tiny\"\n")),
      #("../escaped.txt", bit_array.from_string("pwned")),
    ])

  use work_dir <- with_temp_dir()
  let assert Error(errors) = ingest.extract(archive, work_dir)
  assert list.any(errors, fn(e) {
    case e {
      UnsafeEntry(name, _) -> name == "../escaped.txt"
      _ -> False
    }
  })

  // Nothing was written into work_dir at all - list_entries validates
  // *before* extract touches the filesystem, so a bad entry anywhere in
  // the archive means none of it lands, not just the bad file.
  let assert Ok(remaining) = simplifile.read_directory(work_dir)
  assert remaining == []
}

pub fn an_absolute_path_archive_is_rejected_test() {
  let assert Ok(archive) =
    test_tar_builder.create([#("/etc/passwd", bit_array.from_string("x"))])

  use work_dir <- with_temp_dir()
  let assert Error([UnsafeEntry("/etc/passwd", _)]) =
    ingest.extract(archive, work_dir)
}

pub fn not_a_tar_archive_at_all_is_a_corrupt_archive_error_test() {
  use work_dir <- with_temp_dir()
  let assert Error([CorruptArchive(_reason)]) =
    ingest.extract(bit_array.from_string("definitely not a tar file"), work_dir)
}

fn with_temp_dir(run: fn(String) -> a) -> a {
  let work_dir = "tmp-ingest-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(work_dir)
  let result = run(work_dir)
  let assert Ok(Nil) = simplifile.delete(work_dir)
  result
}
