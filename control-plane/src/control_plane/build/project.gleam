//// Validates that an already-extracted directory is a real, buildable
//// Gleam project: `gleam.toml` present and parses, required fields
//// present, `src/` exists, and a root module matching the project name
//// exists.
////
//// Deliberately doesn't depend on `ingest.gleam` at all: this operates on
//// a directory that's already on disk, however it got there - extracted
//// by `ingest.extract`, or a fixture directory in a test. That keeps this
//// directly testable against fixture directories without needing to
//// build tar bytes for every case (see the task's own suggestion to build
//// one fixture directory per case).
////
//// Whether persisting the resulting `ProjectDescriptor` is this module's
//// job: it isn't. `docs/data-model.md`'s `Release` already has a place
//// for a built artifact reference (`artifact_ref`) once a build actually
//// happens - creating/updating that row is "Implement erlang-shipment
//// build orchestration"'s job (still Backlog), not this task's. This
//// module only produces the typed descriptor; what a caller does with it
//// is out of scope here.

import control_plane/build/manifest.{type Manifest, type ManifestError}
import filepath
import gleam/list
import simplifile

pub type ProjectDescriptor {
  ProjectDescriptor(manifest: Manifest, root_dir: String)
}

pub type ValidationError {
  /// No `gleam.toml` at the project root at all.
  MissingManifest
  /// `gleam.toml` exists but didn't parse, or was missing/had invalid
  /// required fields - see `manifest.ManifestError` for which.
  ManifestInvalid(error: ManifestError)
  MissingSrcDir
  /// `expected` is the module filename that should have existed under
  /// `src/` (the project name plus `.gleam`) - carried here so a caller
  /// doesn't have to reconstruct it from the manifest again.
  MissingEntrypoint(expected: String)
}

/// Validates the project rooted at `root_dir`, collecting every problem
/// found rather than stopping at the first - a caller surfacing this to
/// whoever pushed the project can report everything wrong at once
/// instead of a fix-one-resubmit-find-the-next-one loop. The one
/// exception is a missing/unparseable manifest itself: every other check
/// depends on knowing the project's name, so there's nothing meaningful
/// left to collect once that's failed.
pub fn validate(
  root_dir: String,
) -> Result(ProjectDescriptor, List(ValidationError)) {
  case read_manifest(root_dir) {
    Error(errors) -> Error(errors)
    Ok(manifest) -> {
      let src_dir = filepath.join(root_dir, "src")
      let src_errors = case simplifile.is_directory(src_dir) {
        Ok(True) -> []
        _ -> [MissingSrcDir]
      }
      // Checking the entrypoint needs src/ to exist to mean anything -
      // skip it rather than report a second, redundant "missing" error.
      let entrypoint_errors = case src_errors {
        [] -> check_entrypoint(src_dir, manifest.name)
        _ -> []
      }

      case list.append(src_errors, entrypoint_errors) {
        [] -> Ok(ProjectDescriptor(manifest, root_dir))
        errors -> Error(errors)
      }
    }
  }
}

fn check_entrypoint(src_dir: String, name: String) -> List(ValidationError) {
  let module_filename = name <> ".gleam"
  let entrypoint = filepath.join(src_dir, module_filename)
  case simplifile.is_file(entrypoint) {
    Ok(True) -> []
    _ -> [MissingEntrypoint(module_filename)]
  }
}

fn read_manifest(root_dir: String) -> Result(Manifest, List(ValidationError)) {
  let manifest_path = filepath.join(root_dir, "gleam.toml")
  case simplifile.is_file(manifest_path) {
    Ok(True) ->
      case simplifile.read(manifest_path) {
        Ok(content) ->
          case manifest.parse(content) {
            Ok(parsed) -> Ok(parsed)
            Error(errors) -> Error(list.map(errors, ManifestInvalid))
          }
        // The path existed a moment ago (is_file checked it) but became
        // unreadable before the read - a real if rare race, treated the
        // same as never having had a manifest rather than a distinct
        // error case nothing downstream would handle differently.
        Error(_) -> Error([MissingManifest])
      }
    _ -> Error([MissingManifest])
  }
}
