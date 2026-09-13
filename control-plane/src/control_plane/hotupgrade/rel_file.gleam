//// Synthesizes the `.rel` file `systools:make_relup/4` needs for each
//// side of the upgrade - `gleam export erlang-shipment` doesn't
//// produce one at all (verified directly against a real shipment: no
//// `.rel` anywhere in its output), since a `.rel` describes a whole
//// *release* (every app plus `kernel`/`stdlib`/`sasl`, which don't
//// appear as their own directories in a shipment either), not a
//// single app the way the rest of a shipment is laid out.
////
//// `kernel`/`stdlib`/`sasl` are included by name here but
//// deliberately never given their own entry in `relup.gleam`'s
//// `path` option - confirmed directly that `systools:make_relup`
//// resolves all three from the *running* system's own code path with
//// no explicit path needed, which is also exactly why their versions
//// here have to come from `beam_analysis`'s `otp_app_version` (the
//// actual running system), never hardcoded: a hardcoded version that
//// drifts from the real runtime would make `systools` reject the
//// `.rel` outright once the running system doesn't have that exact
//// build available (the task brief's own "generate in an environment
//// matching your node image exactly" warning, structurally enforced
//// rather than left as a caution in a comment).

pub type ReleaseApps {
  ReleaseApps(kernel_vsn: String, stdlib_vsn: String, sasl_vsn: String)
}

/// `name`/`vsn` identify the whole release (the project's own top-level
/// app and its version - see `hotupgrade.gleam`), `apps` is every
/// project/dependency application in the shipment (`{AppName,
/// AppVsn}`, already excluding kernel/stdlib/sasl - those are added
/// here, not expected in `apps`).
pub fn write(
  path path: String,
  name name: String,
  vsn vsn: String,
  erts_vsn erts_vsn: String,
  otp_apps otp_apps: ReleaseApps,
  apps apps: List(#(String, String)),
) -> Result(Nil, String) {
  let full_apps = [
    #("kernel", otp_apps.kernel_vsn),
    #("stdlib", otp_apps.stdlib_vsn),
    #("sasl", otp_apps.sasl_vsn),
    ..apps
  ]
  ffi_write_rel_file(path, name, vsn, erts_vsn, full_apps)
}

@external(erlang, "control_plane_hotupgrade_beam_ffi", "write_rel_file")
fn ffi_write_rel_file(
  path: String,
  name: String,
  vsn: String,
  erts_vsn: String,
  apps: List(#(String, String)),
) -> Result(Nil, String)
