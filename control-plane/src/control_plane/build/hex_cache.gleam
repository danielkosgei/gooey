//// Content-addressed cache for erlang-shipment builds, so a rebuild
//// with unchanged dependencies skips network fetches and compilation
//// entirely. Two layers, deliberately keyed differently (see
//// `compute_key`):
////
////   - **sources**: `build/packages/` (the fetched, unpacked Hex
////     package sources) - keyed by the project's declared+resolved
////     dependencies alone, independent of the sandbox's toolchain,
////     since package *source code* doesn't change when the compiler
////     does. A hit here just lets `gleam deps download` skip
////     re-fetching from Hex - confirmed empirically (its own log
////     drops the "Downloading packages" line when `build/packages`
////     is already present) rather than assumed.
////   - **artifacts**: the final `build/erlang-shipment/` output -
////     keyed additionally by the sandbox's real image identity (see
////     `sandbox.image_id`), since compiled `.beam` files aren't
////     portable across a different gleam/OTP build. A hit here skips
////     the sandboxed build *entirely* (see `cached_sandbox_run`) -
////     not because gleam's own incremental compiler is asked to
////     notice the cache (it doesn't reliably: a real test found
////     copying `build/prod` into a fresh checkout still triggered a
////     full recompile even with the restored files' mtimes forced
////     newer than the source - gleam's own staleness check depends
////     on something this cache doesn't try to reverse-engineer), but
////     because this layer bypasses gleam's compiler altogether and
////     serves the previously-produced shipment directly.
////
//// Storage is local disk (`GOOEY_BUILD_CACHE_DIR`, default
//// `~/.cache/gooey/build-cache`) - deliberately not the S3-compatible
//// artifact store `build/artifact_storage.gleam` uses for finished
//// releases: this cache is read on every build (unlike a release
//// artifact, fetched once per deploy), so avoiding a network round
//// trip per check matters here in a way it doesn't there. Local-disk-
//// only is a real, explicit v1 scope limit, not an oversight - a
//// build that lands on a different host than its predecessor gets no
//// benefit from this cache at all. See docs/build-orchestration.md.
////
//// Writes are atomic: staged into a uniquely-named temp directory,
//// then `simplifile.rename`d into place (POSIX `rename(2)`, atomic on
//// the same filesystem) - a killed or failed write is invisible to
//// readers (the final path either doesn't exist yet, or is fully
//// populated, never partial), and two builds racing to populate the
//// same key just have the second overwrite the first - wasted work,
//// not corruption, since both would produce the same deterministic
//// output for the same key.
////
//// Not implemented (explicit v1 scope, not an oversight - see this
//// task's own brief): cache eviction/GC. The cache grows unbounded;
//// a follow-up should add LRU-by-size or LRU-by-age cleanup.

import control_plane/build/sandbox
import envoy
import filepath
import gleam/bit_array
import gleam/crypto
import gleam/result
import gleam/string
import simplifile
import youid/uuid

pub type Layer {
  Sources
  Artifacts
}

pub type CacheRoot {
  CacheRoot(dir: String)
}

pub type CacheKey {
  CacheKey(sources: String, artifacts: String)
}

/// Reads `GOOEY_BUILD_CACHE_DIR`; falls back to `~/.cache/gooey/build-cache`.
pub fn cache_root_from_env() -> CacheRoot {
  case envoy.get("GOOEY_BUILD_CACHE_DIR") {
    Ok(dir) -> CacheRoot(dir)
    Error(_) ->
      case envoy.get("HOME") {
        Ok(home) -> CacheRoot(home <> "/.cache/gooey/build-cache")
        Error(_) -> CacheRoot("/tmp/gooey-build-cache")
      }
  }
}

/// Hashes the project's `gleam.toml` (its declared dependencies) and
/// `manifest.toml` if present (its *resolved* dependency graph - a
/// user project isn't guaranteed to have committed one, so this is
/// best-effort precision, not a requirement) into `sources`, then
/// folds in `toolchain_id` (see `sandbox.image_id`) for `artifacts`.
/// `Error` only if `gleam.toml` itself can't be read - by the time
/// this is called the project has already passed `project.validate`,
/// so that would mean the filesystem changed out from under this call,
/// not a normal "no cache for you" situation.
pub fn compute_key(
  root_dir: String,
  toolchain_id: Result(String, Nil),
) -> Result(CacheKey, String) {
  use gleam_toml <- result.try(
    simplifile.read(filepath.join(root_dir, "gleam.toml"))
    |> result.map_error(fn(e) {
      "could not read gleam.toml: " <> simplifile.describe_error(e)
    }),
  )
  let manifest_toml =
    simplifile.read(filepath.join(root_dir, "manifest.toml"))
    |> result.unwrap("")

  let sources_input = gleam_toml <> "\u{0}" <> manifest_toml
  let sources_key = sha256_hex(sources_input)
  let artifacts_key = case toolchain_id {
    Ok(id) -> sha256_hex(sources_input <> "\u{0}" <> id)
    // No known toolchain identity - fall back to a key that can never
    // collide with a real one, so this layer is effectively disabled
    // rather than risking a false hit against the wrong toolchain.
    Error(Nil) ->
      sha256_hex(sources_input <> "\u{0}unknown-toolchain-" <> uuid.v4_string())
  }
  Ok(CacheKey(sources: sources_key, artifacts: artifacts_key))
}

fn layer_dir(cache_root: CacheRoot, layer: Layer) -> String {
  let name = case layer {
    Sources -> "sources"
    Artifacts -> "artifacts"
  }
  filepath.join(cache_root.dir, name)
}

pub fn has_entry(cache_root: CacheRoot, layer: Layer, key: String) -> Bool {
  simplifile.is_directory(filepath.join(layer_dir(cache_root, layer), key))
  == Ok(True)
}

/// Copies a cached entry's contents into `dest_dir` (created if
/// needed). Read-only against the cache entry itself - safe to call
/// concurrently with other readers, and with a concurrent `store` of a
/// *different* key.
pub fn restore(
  cache_root: CacheRoot,
  layer: Layer,
  key: String,
  dest_dir: String,
) -> Result(Nil, String) {
  let entry_dir = filepath.join(layer_dir(cache_root, layer), key)
  simplifile.copy_directory(entry_dir, dest_dir)
  |> result.map_error(fn(e) {
    "could not restore cache entry: " <> simplifile.describe_error(e)
  })
}

/// Atomically publishes `source_dir`'s contents as the cache entry at
/// `cache_root/<layer>/<key>` - see this module's own doc comment for
/// why the temp-dir-then-rename sequencing is what makes this safe
/// under concurrent writers.
pub fn store(
  cache_root: CacheRoot,
  layer: Layer,
  key: String,
  source_dir: String,
) -> Result(Nil, String) {
  let dir = layer_dir(cache_root, layer)
  let tmp_dir = filepath.join(dir, ".tmp-" <> uuid.v4_string())
  let final_dir = filepath.join(dir, key)

  use _ <- result.try(
    simplifile.create_directory_all(dir)
    |> result.map_error(fn(e) {
      "could not create cache directory: " <> simplifile.describe_error(e)
    }),
  )
  use _ <- result.try(
    simplifile.copy_directory(source_dir, tmp_dir)
    |> result.map_error(fn(e) {
      let _ = simplifile.delete(tmp_dir)
      "could not stage cache entry: " <> simplifile.describe_error(e)
    }),
  )
  // A concurrent writer to the SAME key may have already published
  // `final_dir` by the time this renames over it - deliberately not
  // treated as an error (see the module doc: last writer wins, both
  // would produce the same deterministic output for the same key).
  let _ = simplifile.delete(final_dir)
  simplifile.rename(at: tmp_dir, to: final_dir)
  |> result.map_error(fn(e) {
    let _ = simplifile.delete(tmp_dir)
    "could not publish cache entry: " <> simplifile.describe_error(e)
  })
}

/// Runs the sandboxed build with caching layered on top of
/// `sandbox.run` - a drop-in replacement returning the identical
/// result type, so callers (see `build/orchestrate.gleam`) don't need
/// to know or care whether the result came from a real build or a
/// cache hit.
///
/// On an **artifacts** hit: skips `sandbox.run` (and therefore the
/// whole Docker container lifecycle) entirely, restoring the cached
/// shipment directly.
///
/// On a miss: restores a **sources** hit if there is one (best-effort
/// - `gleam deps download` still runs either way, it just skips
/// re-fetching what's already there), runs the real sandboxed build,
/// and - only on success - writes through to both cache layers so the
/// next build benefits.
///
/// Every cache operation here is best-effort: a failure to read,
/// restore, or populate the cache never fails the build itself, only
/// falls back to (or continues as) a real one.
pub fn cached_sandbox_run(
  project_dir project_dir: String,
  cache_root cache_root: CacheRoot,
  timeout_ms timeout_ms: Int,
) -> Result(sandbox.SandboxOutcome, sandbox.SandboxError) {
  case compute_key(project_dir, sandbox.image_id()) {
    Error(_) -> sandbox.run(project_dir, timeout_ms)
    Ok(key) ->
      case has_entry(cache_root, Artifacts, key.artifacts) {
        True -> {
          let shipment_dir = project_dir <> "/build/erlang-shipment"
          case restore(cache_root, Artifacts, key.artifacts, shipment_dir) {
            Ok(Nil) ->
              Ok(sandbox.SandboxOutcome(
                shipment_dir,
                "(build cache hit, key=" <> key.artifacts <> ")",
              ))
            // Corrupt or partially-readable cache entry - fall back to
            // a real build rather than serving something broken.
            Error(_) ->
              run_and_populate(project_dir, cache_root, key, timeout_ms)
          }
        }
        False -> {
          case has_entry(cache_root, Sources, key.sources) {
            True -> {
              let _ =
                restore(
                  cache_root,
                  Sources,
                  key.sources,
                  project_dir <> "/build/packages",
                )
              Nil
            }
            False -> Nil
          }
          run_and_populate(project_dir, cache_root, key, timeout_ms)
        }
      }
  }
}

fn run_and_populate(
  project_dir: String,
  cache_root: CacheRoot,
  key: CacheKey,
  timeout_ms: Int,
) -> Result(sandbox.SandboxOutcome, sandbox.SandboxError) {
  case sandbox.run(project_dir, timeout_ms) {
    Error(err) -> Error(err)
    Ok(outcome) -> {
      let _ =
        store(
          cache_root,
          Sources,
          key.sources,
          project_dir <> "/build/packages",
        )
      let _ = store(cache_root, Artifacts, key.artifacts, outcome.shipment_dir)
      Ok(outcome)
    }
  }
}

fn sha256_hex(data: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(data))
  |> bit_array.base16_encode
  |> string.lowercase
}
