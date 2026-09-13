//// Tests `tar_ffi.create_gzip` against the real `erl_tar` FFI path,
//// round-tripping through `extract`/`list_entries` (already proven
//// against real archives by ingest_extract_test.gleam) rather than
//// trusting `erl_tar:create/3`'s directory-recursion behaviour from
//// memory alone.

import control_plane/build/ingest
import control_plane/build/tar_ffi
import gleam/list
import simplifile
import youid/uuid

pub fn create_gzip_packages_a_directory_tree_without_a_wrapping_entry_test() {
  use source_dir <- with_temp_dir()
  let assert Ok(Nil) = simplifile.create_directory_all(source_dir <> "/src")
  let assert Ok(Nil) =
    simplifile.write(source_dir <> "/gleam.toml", "name = \"tiny\"\n")
  let assert Ok(Nil) =
    simplifile.write(source_dir <> "/src/tiny.gleam", "pub fn main() { Nil }\n")

  use out_dir <- with_temp_dir()
  let dest_path = out_dir <> "/tiny.tar.gz"

  assert tar_ffi.create_gzip(source_dir, dest_path) == Ok(Nil)

  let assert Ok(archive_bytes) = simplifile.read_bits(dest_path)
  let assert Ok(entries) = tar_ffi.list_entries(archive_bytes)
  let names = list.map(entries, fn(e) { e.0 })

  // Names are bare ("gleam.toml", "src/tiny.gleam") - no wrapping
  // top-level directory entry (that would add a "tiny/" prefix to
  // everything) and no "./" prefix (what a plain
  // `tar czf x -C dir .` invocation would leave on every entry).
  assert list.contains(names, "gleam.toml")
  assert list.contains(names, "src/tiny.gleam")
  assert !list.any(names, fn(n) { n == source_dir })

  use extracted_dir <- with_temp_dir()
  assert ingest.extract(archive_bytes, extracted_dir) == Ok(Nil)

  let assert Ok(manifest) = simplifile.read(extracted_dir <> "/gleam.toml")
  assert manifest == "name = \"tiny\"\n"
  let assert Ok(source) = simplifile.read(extracted_dir <> "/src/tiny.gleam")
  assert source == "pub fn main() { Nil }\n"
}

fn with_temp_dir(run: fn(String) -> a) -> a {
  let work_dir = "tmp-tar-ffi-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(work_dir)
  let result = run(work_dir)
  let assert Ok(Nil) = simplifile.delete(work_dir)
  result
}
