//// Thin typed wrapper around `systools:make_relup/4` and the two
//// runtime facts `rel_file.gleam` needs to synthesize a `.rel` that
//// matches the system actually running this code - see that module's
//// own doc comment for why hardcoding either would defeat the whole
//// point.

/// The running system's own `erlang:system_info(version)` - the ERTS
/// version a synthesized `.rel` file declares.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "erts_version")
pub fn erts_version() -> String

/// The running system's own installed version of `kernel`/`stdlib`/
/// `sasl` (or any other OTP application) - `Error(Nil)` if it isn't
/// installed at all, which would mean this code isn't running on a
/// real Erlang/OTP system.
@external(erlang, "control_plane_hotupgrade_beam_ffi", "otp_app_version")
pub fn otp_app_version(app: String) -> Result(String, Nil)

/// Generates `<out_dir>/relup` from the two already-written `.rel`
/// files named `new_rel_name`/`old_rel_name` (their basenames, no
/// `.rel` extension - `systools`'s own convention) - both expected to
/// already sit in `out_dir` itself (`systools` looks for `.rel` files
/// relative to its own current directory, not `path`; `path` is only
/// for `.app`/`.beam`/`.appup` lookups - see `hotupgrade.gleam`'s own
/// orchestration for how `out_dir` is set up). `path_dirs` must
/// contain every project/dependency app's `ebin` directory referenced
/// by *either* `.rel` (old and new versions both, since a relup has
/// to reload some modules from the old version's own bytecode too) -
/// deliberately not `kernel`/`stdlib`/`sasl` (see `rel_file.gleam`'s
/// own doc comment on why those resolve automatically).
///
/// The new release's `.appup` files must already be written into
/// their respective app directories under `path_dirs` before this is
/// called - `appup.gleam`'s job, and `systools` itself refuses to run
/// at all otherwise (confirmed directly, not assumed: "Could not open
/// file .../App.appup" is the literal failure if one is missing for a
/// changed app).
@external(erlang, "control_plane_hotupgrade_beam_ffi", "make_relup")
pub fn make_relup(
  new_rel_name new_rel_name: String,
  old_rel_name old_rel_name: String,
  path_dirs path_dirs: List(String),
  out_dir out_dir: String,
) -> Result(Nil, String)
