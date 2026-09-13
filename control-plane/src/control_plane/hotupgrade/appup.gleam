//// Turns one app's `List(module_diff.ModuleDiff)` into a real
//// `.appup` file - `{NewVsn, [{OldVsn, UpInstrs}], [{OldVsn,
//// DownInstrs}]}`, the shape `systools:make_relup/4` itself requires
//// to already exist (in the *new* release's `ebin/`) before it will
//// even look at a release - confirmed directly: `make_relup` refuses
//// with "Could not open file .../App.appup" otherwise, which is why
//// this has to run before `relup.gleam`, not the other way round.
////
//// Never called for an app this task's own `Blocked` classification
//// already ruled out - `hotupgrade.gleam`'s orchestration only
//// reaches this for apps whose every module change classified as one
//// of the provably-safe shapes.

import control_plane/hotupgrade/module_diff.{type ModuleDiff}
import gleam/list

/// Renders and writes `path` (expected to be `<new-app-ebin>/<app>.appup`).
/// `diffs` should already be filtered to real changes -
/// `module_diff.Unchanged` modules don't get an instruction at all, so
/// passing them through is harmless (this function skips them itself)
/// but wasteful; `hotupgrade.gleam` filters upstream anyway since it
/// needs the filtered list for its own report.
pub fn write(
  path path: String,
  new_vsn new_vsn: String,
  old_vsn old_vsn: String,
  diffs diffs: List(ModuleDiff),
) -> Result(Nil, String) {
  let up = list.filter_map(diffs, up_instruction)
  let down = list.filter_map(diffs, down_instruction)
  ffi_write_appup(path, new_vsn, old_vsn, up, down)
}

/// The upgrade direction (old -> new): additions add, removals
/// delete, everything else reloads/updates as classified.
fn up_instruction(diff: ModuleDiff) -> Result(#(String, String), Nil) {
  case diff.action {
    module_diff.Unchanged -> Error(Nil)
    module_diff.AddModule -> Ok(#("add_module", diff.module))
    module_diff.DeleteModule -> Ok(#("delete_module", diff.module))
    module_diff.LoadModule -> Ok(#("load_module", diff.module))
    module_diff.UpdateAdvanced -> Ok(#("update_advanced", diff.module))
    module_diff.Blocked(_) -> Error(Nil)
  }
}

/// The downgrade direction (new -> old): the mirror image of the
/// upgrade instruction - a module `add_module`d going up needs
/// `delete_module`d going back down, and vice versa; a reload/update
/// is symmetric either way (the module's *other* version gets loaded,
/// same instruction kind).
fn down_instruction(diff: ModuleDiff) -> Result(#(String, String), Nil) {
  case diff.action {
    module_diff.Unchanged -> Error(Nil)
    module_diff.AddModule -> Ok(#("delete_module", diff.module))
    module_diff.DeleteModule -> Ok(#("add_module", diff.module))
    module_diff.LoadModule -> Ok(#("load_module", diff.module))
    module_diff.UpdateAdvanced -> Ok(#("update_advanced", diff.module))
    module_diff.Blocked(_) -> Error(Nil)
  }
}

@external(erlang, "control_plane_hotupgrade_beam_ffi", "write_appup")
fn ffi_write_appup(
  path: String,
  new_vsn: String,
  old_vsn: String,
  up_instructions: List(#(String, String)),
  down_instructions: List(#(String, String)),
) -> Result(Nil, String)
