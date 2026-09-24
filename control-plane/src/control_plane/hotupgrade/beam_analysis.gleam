//// Typed access to what a compiled `.app`/`.beam` file can tell us
//// about one application/module - versions, dependencies, exports,
//// declared OTP behaviours, and (position-independent) function
//// source text - via `control_plane_hotupgrade_beam_ffi.erl`. This
//// module only reads; `module_diff.gleam` decides what any of it
//// means for hot-upgrade safety.

pub type AppInfo {
  AppInfo(name: String, vsn: String, deps: List(String), modules: List(String))
}

/// Reads a `.app` file (`{application, Name, [{vsn,...}, ...]}` -
/// Erlang term syntax, parsed via `file:consult/1`, the same reader
/// `systools`/`application` themselves use, not a hand-rolled parser).
pub fn read_app_file(path: String) -> Result(AppInfo, String) {
  case ffi_read_app_file(path) {
    Ok(#(name, vsn, deps, modules)) -> Ok(AppInfo(name:, vsn:, deps:, modules:))
    Error(reason) -> Error(reason)
  }
}

@external(erlang, "control_plane_hotupgrade_beam_ffi", "read_app_file")
fn ffi_read_app_file(
  path: String,
) -> Result(#(String, String, List(String), List(String)), String)

/// The compiled module's own content checksum
/// (`beam_lib:md5/1`) - the cheap "are these two .beam files
/// byte-identical" check `module_diff.gleam` runs before ever looking
/// at exports or source text.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "module_md5")
pub fn module_md5(beam_path: String) -> Result(BitArray, String)

/// `{FunctionName, Arity}` for every function the module exports
/// (`module_info/0,1` already filtered out on the Erlang side - it's
/// present on every compiled module regardless of source, never a
/// meaningful hot-upgrade signal).
@external(erlang, "control_plane_hotupgrade_beam_ffi", "module_exports")
pub fn module_exports(beam_path: String) -> Result(List(#(String, Int)), String)

/// The module's own `-behaviour(X)` attribute value(s), if any - `[]`
/// for a module that declares none, which is the normal case, not an
/// error.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "module_behaviours")
pub fn module_behaviours(beam_path: String) -> Result(List(String), String)

/// Every top-level function's source, pretty-printed back from its
/// abstract code and therefore independent of line/column position -
/// two functions that only moved (recompiled at a different line, in
/// a file with unrelated changes above them) compare equal here. Keyed
/// by `{Name, Arity}` so `module_diff.gleam` can match old and new
/// versions of the same function regardless of declaration order.
/// `Error("notfound")` (matching the FFI's own `{error, notfound}`)
/// means the module was compiled without `debug_info` - gleam's own
/// compiler always includes it (verified directly), so this only
/// happens against a hand-built test fixture that skipped it on
/// purpose or by mistake.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "function_sources")
pub fn function_sources(
  beam_path: String,
) -> Result(List(#(#(String, Int), String)), String)

/// Does the module contain native code (a NIF or port driver - an
/// `-on_load` attribute, or a call to `erlang:load_nif/2` /
/// `erl_ddll:load*`) that a BEAM code swap can't safely upgrade?
@external(erlang, "control_plane_hotupgrade_beam_ffi", "module_native")
pub fn module_native(beam_path: String) -> Result(Bool, String)

/// `"name/arity"` for each function that loops by calling itself
/// *locally* around a `receive` rather than through its module - such
/// a process never switches to newly loaded code. Best effort: `[]`
/// for a module compiled without abstract code.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "local_loops")
pub fn local_loops(beam_path: String) -> Result(List(String), String)
