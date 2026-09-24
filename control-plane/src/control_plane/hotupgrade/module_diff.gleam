//// Classifies what changed for one module between an old and a new
//// release into the appup instruction it needs (or a reason it can't
//// have one at all). Pure decision logic - `beam_analysis.gleam` is
//// the only thing here that touches a `.beam` file directly.
////
//// The bias this module is built around, straight from the task
//// brief: **false negatives are cheap, false positives are
//// expensive**. Every branch that isn't confidently one of the small
//// set of provably-safe shapes (identical bytes, a pure function-body
//// change, a brand-new or removed module, a `gen_server`/`gen_statem`
//// with a real `code_change/3` to hand the new state shape to) ends
//// in `Blocked`, not a guess.

import control_plane/hotupgrade/beam_analysis
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Action {
  /// Byte-identical `.beam` - no appup instruction at all, this
  /// module doesn't appear in the generated `.appup`.
  Unchanged
  /// A module present in the new app's module list but not the old
  /// one - `{add_module, Mod}`.
  AddModule
  /// A module present in the old app's module list but not the new
  /// one - `{delete_module, Mod}`.
  DeleteModule
  /// Changed, but not a behaviour this module treats specially, and
  /// not a `gen_server`/`gen_statem` - `{load_module, Mod}`. Covers
  /// both "pure function body change, same exports" and "a function
  /// was added/removed within an otherwise-ordinary module": either
  /// way, reloading the module's code is the whole instruction: a
  /// module's own `add_module`/`delete_module` codes are for the
  /// module *itself* appearing or disappearing from the app, not for
  /// individual functions inside one that stays.
  LoadModule
  /// Changed, is a `gen_server`/`gen_statem`, and the new version
  /// exports `code_change/3` - `{update, Mod, {advanced, Extra}}`.
  /// `Extra` is a placeholder (`[]`) here, not a semantically
  /// meaningful value - this module has no way to know what a given
  /// `code_change/3` actually expects to receive as its third
  /// argument; most real implementations ignore it or pattern-match
  /// loosely enough that an empty list is harmless, but a caller with
  /// a `code_change/3` that depends on a specific `Extra` shape needs
  /// to hand-edit the generated `.appup` - documented, not silently
  /// assumed away.
  UpdateAdvanced
  Blocked(reason: BlockReason)
}

pub type BlockReason {
  /// Either version declares the `supervisor` behaviour and the
  /// module changed at all. Deliberately not narrowed to "only when
  /// the child spec actually changed" - the task brief is explicit
  /// that this is the named trap to hard-block, not get clever about:
  /// OTP has no supported hot-upgrade path for supervisor structure at
  /// all, so there's nothing to try to be more precise about.
  SupervisorChanged
  /// A `gen_server`/`gen_statem` changed but the new version has no
  /// `code_change/3` - the state record a running process is holding
  /// won't be transformed at all, and it silently starts getting fed
  /// state shaped for a version it never ran. This is the check the
  /// task brief calls "load-bearing, not a nice-to-have": Gleam
  /// records compile to plain tuples with no runtime type tag, so a
  /// field added/removed/reordered is invisible in a Gleam-level diff
  /// and *only* catchable this way.
  MissingCodeChange
  /// The module's own set of declared behaviours differs between old
  /// and new (gained one, lost one, or swapped which one) - not
  /// explicitly handled by anything in this module, so blocked rather
  /// than guessed at.
  BehaviourChanged(old: List(String), new: List(String))
  /// Either version contains a NIF or port driver (an `-on_load`
  /// attribute, `erlang:load_nif/2`, or `erl_ddll:load*`). Native code
  /// holds C-level state and code pointers a BEAM code swap knows
  /// nothing about - always a cold deploy.
  NativeCode
}

/// Not blocking on its own - attached to whatever `Action` a module
/// otherwise gets, surfaced in the report as extra context. A module
/// that calls `ets:new`/`persistent_term:put`/`persistent_term:erase`
/// owns state `code_change/3` can't see or transform at all (it only
/// ever touches the `State` term `code_change/3` itself receives) -
/// the task brief's own risk callout: "flag modules that own such
/// state as higher-risk even if the code diff looks trivial."
/// Detected via a plain substring scan of the module's own
/// pretty-printed function sources - not a full call-graph analysis,
/// deliberately: a false positive here just adds a warning to read,
/// not a wrongly-blocked deploy, so a cheap heuristic is the right
/// tradeoff.
pub type Warning {
  OwnsExternalState(kind: String)
  /// A hand-written process loop (`loop(State) -> receive ... loop(New)`)
  /// that calls itself locally instead of through its module: a local
  /// call never switches to new code, so processes running it stay on
  /// the *old* version until they exit - and a second upgrade's purge
  /// then targets them. Non-blocking (the runtime pre-flight refuses an
  /// upgrade that would actually kill such a process), but worth
  /// surfacing while the code is being written.
  LocalLoop(function: String)
}

pub type ModuleDiff {
  ModuleDiff(module: String, action: Action, warnings: List(Warning))
}

/// `old_beam`/`new_beam` are `None` exactly when the module doesn't
/// exist on that side at all (added or removed between releases).
pub fn classify(
  module module: String,
  old_beam old_beam: Option(String),
  new_beam new_beam: Option(String),
) -> Result(ModuleDiff, String) {
  case old_beam, new_beam {
    None, Some(_) -> Ok(ModuleDiff(module, AddModule, []))
    Some(_), None -> Ok(ModuleDiff(module, DeleteModule, []))
    None, None ->
      Error(
        "classify called for module "
        <> module
        <> " with neither an old nor a new .beam path",
      )
    Some(old_path), Some(new_path) -> {
      use old_md5 <- result.try(beam_analysis.module_md5(old_path))
      use new_md5 <- result.try(beam_analysis.module_md5(new_path))
      case old_md5 == new_md5 {
        True -> Ok(ModuleDiff(module, Unchanged, []))
        False -> classify_changed(module, old_path, new_path)
      }
    }
  }
}

fn classify_changed(
  module: String,
  old_path: String,
  new_path: String,
) -> Result(ModuleDiff, String) {
  use old_behaviours <- result.try(beam_analysis.module_behaviours(old_path))
  use new_behaviours <- result.try(beam_analysis.module_behaviours(new_path))
  let warnings = warnings_for(new_path)
  use old_native <- result.try(beam_analysis.module_native(old_path))
  use new_native <- result.try(beam_analysis.module_native(new_path))

  let is_supervisor =
    list.contains(old_behaviours, "supervisor")
    || list.contains(new_behaviours, "supervisor")

  case old_native || new_native, is_supervisor {
    // Native code first: nothing about a NIF/port driver can be
    // reasoned about at the BEAM level, whatever else changed.
    True, _ -> Ok(ModuleDiff(module, Blocked(NativeCode), warnings))
    False, True -> Ok(ModuleDiff(module, Blocked(SupervisorChanged), warnings))
    False, False ->
      classify_non_supervisor(
        module,
        new_path,
        old_behaviours,
        new_behaviours,
        warnings,
      )
  }
}

fn classify_non_supervisor(
  module: String,
  new_path: String,
  old_behaviours: List(String),
  new_behaviours: List(String),
  warnings: List(Warning),
) -> Result(ModuleDiff, String) {
  case same_behaviour_set(old_behaviours, new_behaviours) {
    False ->
      Ok(ModuleDiff(
        module,
        Blocked(BehaviourChanged(old_behaviours, new_behaviours)),
        warnings,
      ))
    True -> {
      let is_stateful_behaviour =
        list.contains(new_behaviours, "gen_server")
        || list.contains(new_behaviours, "gen_statem")

      case is_stateful_behaviour {
        False -> {
          // Not a gen_server/gen_statem, but a hand-rolled `proc_lib` +
          // `sys` process (which is what `gleam_otp` actors are) is
          // upgradable the same way if it implements
          // `system_code_change/4`: it needs the `update` instruction,
          // not a bare reload, or its state never gets migrated.
          use new_exports <- result.try(beam_analysis.module_exports(new_path))
          case list.contains(new_exports, #("system_code_change", 4)) {
            True -> Ok(ModuleDiff(module, UpdateAdvanced, warnings))
            False -> Ok(ModuleDiff(module, LoadModule, warnings))
          }
        }
        True -> {
          use new_exports <- result.try(beam_analysis.module_exports(new_path))
          case list.contains(new_exports, #("code_change", 3)) {
            True -> Ok(ModuleDiff(module, UpdateAdvanced, warnings))
            False ->
              Ok(ModuleDiff(module, Blocked(MissingCodeChange), warnings))
          }
        }
      }
    }
  }
}

fn same_behaviour_set(old: List(String), new: List(String)) -> Bool {
  let old_sorted = list.sort(old, string.compare)
  let new_sorted = list.sort(new, string.compare)
  old_sorted == new_sorted
}

fn warnings_for(beam_path: String) -> List(Warning) {
  case beam_analysis.function_sources(beam_path) {
    Error(_) -> []
    Ok(sources) -> {
      let all_text =
        sources
        |> list.map(fn(entry) { entry.1 })
        |> string.join("\n")

      [
        #("ets", string.contains(all_text, "ets:new")),
        #(
          "persistent_term",
          string.contains(all_text, "persistent_term:put")
            || string.contains(all_text, "persistent_term:erase"),
        ),
      ]
      |> list.filter_map(fn(entry) {
        case entry.1 {
          True -> Ok(OwnsExternalState(entry.0))
          False -> Error(Nil)
        }
      })
    }
  }
  |> list.append(local_loop_warnings(beam_path))
}

fn local_loop_warnings(beam_path: String) -> List(Warning) {
  case beam_analysis.local_loops(beam_path) {
    Ok(loops) -> list.map(loops, LocalLoop)
    Error(_) -> []
  }
}
