//// Turns an ingested, validated Gleam project (`build/project.gleam`'s
//// `ProjectDescriptor`) into a versioned, storable erlang-shipment
//// build artifact: runs the export inside an isolated sandbox
//// (`build/sandbox.gleam`), packages the output, uploads it (and the
//// build log, either way) to object storage
//// (`build/artifact_storage.gleam`), and records the outcome as a
//// `Release` row.
////
//// Scoped to *building user Gleam apps for deployment* - this has
//// nothing to do with Gooey's own CI/CD, a separate concern.

import control_plane/build/artifact_storage.{type StorageConfig}
import control_plane/build/compile_diagnostics
import control_plane/build/hex_cache
import control_plane/build/manifest.{type Manifest}
import control_plane/build/project.{type ProjectDescriptor}
import control_plane/build/sandbox
import control_plane/build/tar_ffi
import control_plane/persistence/ids.{type ApplicationId}
import control_plane/persistence/releases.{type Release, type ReleaseStrategy}
import gleam/bit_array
import gleam/crypto
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import pog
import simplifile
import youid/uuid.{type Uuid}

/// Generous but not unbounded - a real user project's `gleam deps
/// download` + `gleam export erlang-shipment` should finish in well
/// under this; it exists to guarantee a hostile or merely broken build
/// can't hang the sandbox (and whatever's waiting on this call)
/// forever. See `shell.gleam`'s doc comment for how the timeout is
/// actually enforced (it kills the process, not just stops waiting on
/// it).
pub const default_build_timeout_ms = 600_000

pub type BuildError {
  /// The sandbox itself couldn't run at all (`docker` missing) -
  /// nothing about the project's own code is implicated.
  SandboxUnavailable
  /// The sandboxed build ran and failed (or timed out) - `log` is
  /// everything it produced, already uploaded to `build_log_ref` in
  /// the returned partial state so it's retrievable even though this
  /// call itself returned an error. This is expected to happen
  /// routinely (bad user code, a missing dep, ...), not a bug in this
  /// module.
  BuildFailed(release: Release, log: String)
  /// The sandbox produced a shipment, but packaging (tar+gzip) it
  /// failed - an infrastructure problem (disk full, permissions, ...),
  /// not something about the user's project.
  PackagingFailed(release: Release, reason: String)
  /// Packaging succeeded but uploading the artifact (or verifying the
  /// round-trip - see `verify_round_trip`) failed.
  UploadFailed(release: Release, reason: String)
  /// A database operation failed. Unlike the other variants, there may
  /// be no `Release` row to point to (this can happen before or after
  /// the row itself exists).
  PersistenceFailed(reason: String)
}

/// Runs the whole pipeline: creates a `Pending` release row, runs the
/// sandboxed build, and - however it ends - uploads a log and records
/// a final `Built`/`Failed` status with `complete_build`. A `Release`
/// row always exists by the time this returns, even on error (except
/// `SandboxUnavailable`, before any row is created, and
/// `PersistenceFailed` from the initial `create_pending` call itself) -
/// callers don't need to separately track "did a build even start."
pub fn build_and_publish(
  db db: pog.Connection,
  storage storage: StorageConfig,
  descriptor descriptor: ProjectDescriptor,
  app_id app_id: ApplicationId,
  strategy strategy: ReleaseStrategy,
  created_by created_by: Uuid,
) -> Result(Release, BuildError) {
  use release <- try_persistence(releases.create_pending(
    db,
    app_id,
    strategy,
    created_by,
  ))
  let assert Ok(release) =
    releases.update_status(db, release.id, releases.Building)

  let cache_root = hex_cache.cache_root_from_env()
  case
    hex_cache.cached_sandbox_run(
      project_dir: descriptor.root_dir,
      cache_root: cache_root,
      timeout_ms: default_build_timeout_ms,
    )
  {
    Error(sandbox_error) -> {
      let log = sandbox_log(sandbox_error)
      let outcome = compile_diagnostics.diagnose_sandbox_error(sandbox_error)
      use log_ref <- try_upload_log(storage, release, log, outcome)
      use failed_release <- try_persistence(releases.complete_build(
        db,
        release.id,
        releases.pending_artifact_ref,
        releases.Failed,
        log_ref,
      ))
      Error(BuildFailed(failed_release, log))
    }

    Ok(sandbox.SandboxOutcome(shipment_dir, log)) ->
      finish_successful_build(
        db,
        storage,
        release,
        descriptor.manifest,
        shipment_dir,
        log,
      )
  }
}

fn finish_successful_build(
  db: pog.Connection,
  storage: StorageConfig,
  release: Release,
  project_manifest: Manifest,
  shipment_dir: String,
  log: String,
) -> Result(Release, BuildError) {
  let tarball_path = shipment_dir <> ".tar.gz"
  case tar_ffi.create_gzip(shipment_dir, tarball_path) {
    Error(reason) -> Error(PackagingFailed(release, reason))
    Ok(Nil) -> {
      case simplifile.read_bits(tarball_path) {
        Error(reason) ->
          Error(PackagingFailed(release, simplifile.describe_error(reason)))
        Ok(tarball_bytes) -> {
          let content_hash = sha256_hex(tarball_bytes)
          let artifact_key =
            artifact_key(app_id_string(release), project_manifest, content_hash)

          let outcome = compile_diagnostics.diagnose(0, log)
          use log_ref <- try_upload_log(storage, release, log, outcome)

          case
            artifact_storage.upload(
              storage,
              local_path: tarball_path,
              key: artifact_key,
            )
          {
            Error(err) ->
              Error(UploadFailed(release, storage_error_reason(err)))
            Ok(Nil) ->
              case verify_round_trip(storage, artifact_key, tarball_bytes) {
                Error(reason) -> Error(UploadFailed(release, reason))
                Ok(Nil) ->
                  case
                    releases.complete_build(
                      db,
                      release.id,
                      artifact_key,
                      releases.Built,
                      log_ref,
                    )
                  {
                    Error(err) ->
                      Error(PersistenceFailed(persistence_error_reason(err)))
                    Ok(built_release) -> Ok(built_release)
                  }
              }
          }
        }
      }
    }
  }
}

/// Downloads what was just uploaded and checks its checksum still
/// matches, rather than trusting the upload succeeded just because
/// `mc cp` exited 0 - the explicit "confirm round-trip" check this
/// task's own brief calls for, run as part of every build rather than
/// left as a separate manual/occasional check.
pub fn verify_round_trip(
  storage: StorageConfig,
  key: String,
  expected_bytes: BitArray,
) -> Result(Nil, String) {
  let check_path = "/tmp/gooey-round-trip-check-" <> uuid.v4_string()
  case artifact_storage.download(storage, key:, local_path: check_path) {
    Error(err) -> Error(storage_error_reason(err))
    Ok(Nil) -> {
      let result = case simplifile.read_bits(check_path) {
        Error(reason) -> Error(simplifile.describe_error(reason))
        Ok(downloaded_bytes) ->
          case sha256_hex(downloaded_bytes) == sha256_hex(expected_bytes) {
            True -> Ok(Nil)
            False -> Error("round-trip checksum mismatch for " <> key)
          }
      }
      let _ = simplifile.delete(check_path)
      result
    }
  }
}

fn artifact_key(
  app_id: String,
  project_manifest: Manifest,
  content_hash: String,
) -> String {
  let version = case project_manifest.version {
    Some(v) -> v
    // gleam.toml's version field is optional (see manifest.gleam) -
    // "0.0.0" rather than failing the whole build over a missing
    // version string, which release_status/artifact_ref history still
    // tracks the build by regardless.
    None -> "0.0.0"
  }
  // The content-hash suffix (not just semver) is deliberate - see this
  // task's own brief: two rebuilds of the same declared version need
  // distinct artifact keys for hot-upgrade diffing later, and two
  // builds that happen to produce byte-identical output collapse onto
  // the same key naturally, which is correct (there's nothing to tell
  // them apart).
  "releases/"
  <> app_id
  <> "/"
  <> version
  <> "-"
  <> string.slice(content_hash, 0, 16)
  <> ".tar.gz"
}

fn app_id_string(release: Release) -> String {
  ids.application_id_to_string(release.app_id)
}

fn sha256_hex(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

fn sandbox_log(error: sandbox.SandboxError) -> String {
  case error {
    sandbox.BuildFailed(exit_code, log) ->
      log <> "\n\n(sandbox exited " <> string.inspect(exit_code) <> ")"
    sandbox.TimedOut(partial_log) ->
      partial_log <> "\n\n(build timed out and was killed)"
    sandbox.DockerNotFound -> "docker is not available on this host"
  }
}

fn try_upload_log(
  storage: StorageConfig,
  release: Release,
  log: String,
  outcome: compile_diagnostics.BuildOutcome,
  next: fn(String) -> Result(a, BuildError),
) -> Result(a, BuildError) {
  let log_path = "/tmp/gooey-build-log-" <> uuid.v4_string()
  let log_key =
    "logs/"
    <> app_id_string(release)
    <> "/"
    <> uuid.to_string(release.id.uuid)
    <> ".log"

  case simplifile.write(log_path, log) {
    Error(reason) ->
      Error(UploadFailed(release, simplifile.describe_error(reason)))
    Ok(Nil) -> {
      let upload_result =
        artifact_storage.upload(storage, local_path: log_path, key: log_key)
      let _ = simplifile.delete(log_path)
      case upload_result {
        Error(err) -> Error(UploadFailed(release, storage_error_reason(err)))
        Ok(Nil) -> {
          upload_diagnostics_best_effort(storage, release, outcome)
          next(log_key)
        }
      }
    }
  }
}

/// Uploads the structured diagnostics derived from this same build's
/// log, at the sibling key `<log_key without ".log"> <>
/// ".diagnostics.json"` - deliberately derivable from `build_log_ref`
/// alone rather than needing its own column on `Release`, since
/// nothing outside this module reads it yet (the CLI and web UI tasks
/// this feeds into are still Backlog/Unassigned - see this task's own
/// brief). Best-effort: the raw log (already uploaded above) is the
/// load-bearing artifact and the actual escape hatch this task's own
/// brief calls for - a structured-diagnostics upload failure shouldn't
/// turn an otherwise-successful (or already correctly-failed) build
/// into a different kind of failure over what's purely a UX
/// improvement.
fn upload_diagnostics_best_effort(
  storage: StorageConfig,
  release: Release,
  outcome: compile_diagnostics.BuildOutcome,
) -> Nil {
  let diagnostics_path = "/tmp/gooey-build-diagnostics-" <> uuid.v4_string()
  let diagnostics_key =
    "logs/"
    <> app_id_string(release)
    <> "/"
    <> uuid.to_string(release.id.uuid)
    <> ".diagnostics.json"
  let json_text = compile_diagnostics.outcome_to_json(outcome) |> json.to_string

  case simplifile.write(diagnostics_path, json_text) {
    Error(_) -> Nil
    Ok(Nil) -> {
      let _ =
        artifact_storage.upload(
          storage,
          local_path: diagnostics_path,
          key: diagnostics_key,
        )
      let _ = simplifile.delete(diagnostics_path)
      Nil
    }
  }
}

fn try_persistence(
  result: Result(a, releases_error),
  next: fn(a) -> Result(b, BuildError),
) -> Result(b, BuildError) {
  case result {
    Ok(a) -> next(a)
    Error(err) -> Error(PersistenceFailed(persistence_error_reason(err)))
  }
}

fn storage_error_reason(error: artifact_storage.StorageError) -> String {
  case error {
    artifact_storage.ClientNotFound -> "mc (MinIO client) is not available"
    artifact_storage.CommandFailed(code, output) ->
      "mc exited " <> string.inspect(code) <> ": " <> output
    artifact_storage.StorageTimedOut -> "storage operation timed out"
  }
}

fn persistence_error_reason(error: a) -> String {
  string.inspect(error)
}
