//// Thin typed wrapper around Erlang's `erl_tar` module
//// (`control_plane_build_tar_ffi.erl` does the actual FFI work) - kept
//// separate from `ingest.gleam` so that module's safety-critical
//// validation logic has no FFI surface of its own; everything here is a
//// direct pass-through to what `erl_tar` reports, not a judgment call
//// about what's safe to extract.

pub type EntryType {
  Regular
  Directory
  Symlink
  /// Hard links, device files, FIFOs, and anything else `erl_tar` doesn't
  /// classify as a plain file or directory.
  Other
}

/// Lists every entry in `archive` (name, type, size in bytes) without
/// extracting anything - this is what `ingest.validate_entries` checks
/// before `extract` ever touches the filesystem.
@external(erlang, "control_plane_build_tar_ffi", "list_entries")
pub fn list_entries(
  archive: BitArray,
) -> Result(List(#(String, EntryType, Int)), String)

/// Extracts every entry in `archive` into `work_dir`. Only meant to be
/// called after `list_entries`'s result has passed
/// `ingest.validate_entries` - this performs no safety checks of its own.
@external(erlang, "control_plane_build_tar_ffi", "extract")
pub fn extract(archive: BitArray, work_dir: String) -> Result(Nil, String)

/// Creates a gzip-compressed tarball at `dest_path` containing
/// `source_dir`'s contents (not `source_dir` itself as a wrapping top-
/// level entry - matching `tar czf dest_path -C source_dir .`, what
/// `build/orchestrate.gleam` needs to package a `gleam export
/// erlang-shipment` output tree the same shape it came out of the
/// sandbox in).
@external(erlang, "control_plane_build_tar_ffi", "create_gzip")
pub fn create_gzip(source_dir: String, dest_path: String) -> Result(Nil, String)
